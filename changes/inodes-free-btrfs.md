Kind: fix

# CHANGELOG

- A VM's filesystem stats now report `inodesFree` as `null` on btrfs instead of a misleading `0`. btrfs allocates
  inodes dynamically, so there is no fixed free-inode count; the old `0` read as inode exhaustion, while `null` says
  there is no such budget to report.
