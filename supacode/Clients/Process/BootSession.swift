import Darwin
import Foundation

/// Tells one boot of this machine from the next. Persisted pids are only
/// meaningful within the boot that issued them: after a reboot the numbers
/// restart low and get recycled by system daemons, which answer `kill(pid, 0)`
/// with `EPERM` and so read as "alive". Comparing boot times is the one check
/// that is immune to that.
nonisolated enum BootSession {
  static let defaultsKey = "agentPresence.lastBootTime"

  /// Seconds since the epoch at which the kernel booted, or nil when the
  /// sysctl fails (then the caller falls back to trusting pids).
  static func currentBootTime() -> Int? {
    var boot = timeval()
    var size = MemoryLayout<timeval>.stride
    var mib = [CTL_KERN, KERN_BOOTTIME]
    guard sysctl(&mib, UInt32(mib.count), &boot, &size, nil, 0) == 0, boot.tv_sec > 0 else { return nil }
    return Int(boot.tv_sec)
  }

  /// Whether processes recorded under `recorded` can still be running now.
  /// Unknown on either side means "don't know", which trusts the pid probe.
  static func processesMaySurvive(recorded: Int?, current: Int?) -> Bool {
    guard let recorded, let current else { return true }
    return recorded == current
  }

  /// Reads the boot time the last run saw, then records this one. Call once
  /// per launch before the pid restore, so the comparison is against the
  /// previous run rather than this one.
  static func rotateRecordedBootTime(in defaults: UserDefaults) -> Int? {
    let recorded = defaults.object(forKey: defaultsKey) as? Int
    if let current = currentBootTime() {
      defaults.set(current, forKey: defaultsKey)
    }
    return recorded
  }
}
