/// Moonpool's version: one number for everything a release ships (the Swift package, `moonpoold`, `mp` and the
/// guest agent). It agrees with `VERSION` and the guest crates' version (`guest/Cargo.toml`, `guest/Cargo.lock`);
/// `python3 -I scripts/release-notes.py --check` checks that, and it changes only in a release commit
/// (AGENTS.md → Releases). `0.0.0` means no release yet.
public enum MoonpoolVersion {
  public static let current = "0.1.0-alpha.1"
}
