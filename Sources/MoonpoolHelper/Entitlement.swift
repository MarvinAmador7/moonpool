import Foundation
import Security

/// The entitlement Virtualization.framework requires. The linker's automatic signature does not carry it,
/// so a freshly built binary has to be signed again (SPEC §8).
public enum Entitlement {
  public static let name = "com.apple.security.virtualization"

  /// Whether this process was signed with the entitlement.
  public static var isPresent: Bool {
    guard let task = SecTaskCreateFromSelf(nil) else { return false }
    return (SecTaskCopyValueForEntitlement(task, name as CFString, nil) as? Bool) == true
  }

  /// What to print when it is missing: the reason and a command that fixes it.
  public static func resignInstructions(executable: String) -> String {
    let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return """
      moonpoold: this binary is not signed with the \(name) entitlement, so it cannot start a VM.
      Sign it (ad-hoc, no Developer ID needed):

        printf '%s' '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>\(name)</key><true/></dict></plist>' > /tmp/moonpoold.entitlements \\
          && codesign --force --sign - --entitlements /tmp/moonpoold.entitlements \(quoted)

      From a checkout of the repository, scripts/sign.sh \(quoted) does the same.
      """
  }
}
