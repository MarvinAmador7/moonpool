#!/usr/bin/env bash
# Builds Moonpool guest disk templates: raw sparse btrfs (or ext4) images plus a meta.json.
#
#   scripts/build-template.sh <out-dir> [node22|node22-workload|node22-agents|node22-fx|all]   (default:
#   all; all is the first two)
#
# Writes <out-dir>/node22/{disk.img,meta.json} and
#        <out-dir>/node22-workload/{disk.img,meta.json,patches/*.patch}.
#
# The root disks are btrfs: workspaces (ws.*) are btrfs snapshots. /work is a subvolume and bun's
# cache lives in it. MP_MKFS_BTRFS_OPTS replaces the mkfs.btrfs options. MP_FS=ext4 builds ext4
# disks instead, named node22-ext4 and node22-workload-ext4 (MP_TEMPLATE_SUFFIX replaces the
# "-ext4"); a VM on one runs, without workspaces.
#
# Needs only Docker on the host (linux/arm64 containers), no sudo and nothing installed. Every step
# runs in one short-lived container at a time, limited to $MP_MEMORY and $MP_CPUS. The containers
# and the two intermediate images are removed on exit (MP_KEEP_IMAGES=1 keeps the images).
# See scripts/README.md.
set -euo pipefail

# ---- pinned inputs (all of them go into meta.json and the input hash) ------------------------
BASE_IMAGE='debian@sha256:7ff6ba31527b9e336162fa061746c366c4b2032f4d2cff2078bea43f78efe3f8' # bookworm-slim, 12.15
APT_SNAPSHOT='20261020T213255Z'   # snapshot.debian.org timestamp, the one the base image was built from
APT_PACKAGES='ca-certificates curl git python3 xz-utils unzip patch procps less'
NODE_VERSION='22.23.5'
NODE_SHA256='2babb9eb5264860d540849f4b064a6fbdebcdc323657d9d382ce23d313fd5e09' # node-v$NODE_VERSION-linux-arm64.tar.xz
BUN_VERSION='1.4.5'
BUN_SHA256='18656a3bf0ea5641f5796ae4213b75255579a70a0fded2f337933785568cdf84'  # bun-linux-aarch64.zip
DISK_SIZE='8G'
# node22-agents: node22 plus the two agent CLIs, for bench/spike5.py. npm checks each tarball against
# the registry's integrity value; the two below are compared with what the registry answers first.
# The per-platform packages they pull in are fixed by version only.
CLAUDE_CODE_VERSION='2.1.332'
CLAUDE_CODE_INTEGRITY='sha512-tvSh6bLvEbd97APD31AnojOrRC3AmcRj5R8sF8QIQitu3x2ucOb1kKmTkGDw41kjva+CGJfpkt+wYouk6yv56Q=='
CODEX_VERSION='0.172.0'
CODEX_INTEGRITY='sha512-yHf/6wbw4Zvha2M2ylDhDrU9FgfKLYgV6xSzSjlz3gxQNsiVLkXo+fPGwBqvP0A5geLtZs9wAbq+1v7+ZVWJ0g=='
# node22-fx: node22 plus the fx coding agent (Vercel Labs, github.com/vercel-labs/fx), for the
# agent-adversary runs in bench/spike5.py / SPEC §5.4. Statically linked, so it needs nothing else.
FX_VERSION='v0.0.18'
FX_LINUX_AARCH64_SHA256='432a343b7d0fb15dce454ab1e100401df1ee4f01fb1e689a64557e6b9a57ece5'
# assume_storage_prezeroed: the image is a new sparse file, so mke2fs marks the inode tables and the
# journal as zeroed instead of leaving them to the kernel's lazy-init thread, which would otherwise
# write the inode tables (512 MB here) into every clone after its first mount.
# -i 4096 gives 2M inodes: a node_modules tree is mostly small files, and a second copy of one must fit.
MKFS_OPTS='-t ext4 -m 1 -i 4096 -E assume_storage_prezeroed=1'
SOURCE_DATE_EPOCH='1792531975'    # timestamp written into the superblock

# btrfs (MP_FS=btrfs). The image is made without a mount, by mkfs.btrfs --rootdir --subvol and an
# offline resize. That needs a recent btrfs-progs (subvolumes and hard links in --rootdir: 6.12;
# `filesystem resize --offline`: not in 6.14) and bookworm has 6.2, so mkfs runs in a container of
# Debian testing with btrfs-progs 7.3 from this snapshot.
TOOLS_IMAGE='debian@sha256:d337dc50fa1d5493005d8356c64244e64ec221f72204033e93a62845f2358b05' # forky-slim
TOOLS_APT_SNAPSHOT='20261123T000000Z'
# -m single -d single: one copy of metadata. The default for one device is DUP, which guards against
#    a bad sector under one of the copies; the image is a file on APFS, where that is not the failure
#    to expect, and DUP doubles every metadata write (each snapshot, each commit) and the metadata's
#    share of a clone's private bytes.
# -s 4096 -n 16384: the guest kernel has 4 KiB pages; 16 KiB nodes are the default and keep a
#    node_modules tree shallow. --mixed (data and metadata in the same chunks, for a disk that must
#    stay usable when full) needs -n 4096.
# -K: no discard pass over a file that was created empty a moment ago.
# No compression, the default: the workloads are CPU-bound, the host stores the image sparse either
#    way, and compressed extents cannot be written in place.
# Checksums and features are the mkfs defaults (crc32c, free-space-tree, no-holes, extref,
#    skinny-metadata).
MKFS_BTRFS_OPTS='-m single -d single -s 4096 -n 16384 -K'
BTRFS_SUBVOL='work'                # /work: the project (/work/repo) and bun's cache
BTRFS_BUN_CACHE='/work/.cache/bun' # inside the subvolume, so the cache's hard links into node_modules stay possible

# Workload: react-admin (MIT). Its yarn.lock is migrated by `bun install`, which keeps every version.
WL_REPO='https://github.com/marmelab/react-admin.git'
WL_COMMIT='10255afc6a323b8928c1cb8782d991e3c8957750'
# CYPRESS_INSTALL_BINARY=0: cypress's postinstall downloads a 600 MB browser binary that no command here uses,
# and it would fail an offline install.
WL_ENV='LANG=en_US.UTF-8 NODE_ENV=test BABEL_ENV=cjs CI=true HUSKY=0 CYPRESS_INSTALL_BINARY=0'
WL_INSTALL='bun install'
WL_INSTALL_CHECK='bun install --frozen-lockfile'
WL_TYPECHECK='npx tsc -p packages/ra-core --noEmit'
# The dataProvider specs wait on real timers and fail now and then on a busy host, so they are left out.
WL_TEST="npx jest 'packages/ra-core/src/(?!dataProvider/)'"
WL_BUILD='cd packages/ra-core && npx zshy'
WL_FAIL_TEST='npx jest packages/ra-core/src/util'

# ---- host settings ---------------------------------------------------------------------------
DOCKER=${DOCKER:-docker}
MP_MEMORY=${MP_MEMORY:-3g}
MP_CPUS=${MP_CPUS:-4}
MP_KEEP_IMAGES=${MP_KEEP_IMAGES:-0}
MP_FS=${MP_FS:-btrfs}
case "$MP_FS" in
  ext4)  SUFFIX=${MP_TEMPLATE_SUFFIX--ext4} ;;
  btrfs) SUFFIX=${MP_TEMPLATE_SUFFIX-}
         MKFS_BTRFS_OPTS=${MP_MKFS_BTRFS_OPTS:-$MKFS_BTRFS_OPTS}
         WL_ENV="$WL_ENV BUN_INSTALL_CACHE_DIR=$BTRFS_BUN_CACHE" ;;
  *) echo "MP_FS must be ext4 or btrfs" >&2; exit 2 ;;
esac
T_BASE="node22$SUFFIX"
T_WL="node22-workload$SUFFIX"
T_AG="node22-agents$SUFFIX"
T_FX="node22-fx$SUFFIX"

usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[ $# -ge 1 ] || usage
case "${2:-all}" in node22|node22-workload|node22-agents|node22-fx|all) WHAT=${2:-all} ;; *) usage ;; esac
mkdir -p "$1"
OUT=$(cd "$1" && pwd)

RUN="mp-tpl-$$"
IMG_BASE="moonpool-template-build:node22-$RUN"
IMG_WL="moonpool-template-build:node22-workload-$RUN"
IMG_TOOLS="moonpool-template-build:tools-$RUN"
IMG_AG="moonpool-template-build:node22-agents-$RUN"
IMG_FX="moonpool-template-build:node22-fx-$RUN"
LIMITS=(--memory "$MP_MEMORY" --cpus "$MP_CPUS")

log() { printf '\n== %s\n' "$*" >&2; }
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }

cleanup() {
  code=$?
  for c in base wl verify image tools stage ag agverify agmeta fx fxverify fxmeta; do "$DOCKER" rm -f "$RUN-$c" >/dev/null 2>&1 || true; done
  if [ "$MP_KEEP_IMAGES" != 1 ]; then "$DOCKER" rmi -f "$IMG_BASE" "$IMG_WL" "$IMG_TOOLS" "$IMG_AG" "$IMG_FX" >/dev/null 2>&1 || true; fi
  exit $code
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---- recipes: the scripts that run inside the containers --------------------------------------

recipe_base() { cat <<'EOS'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
umask 022

# apt from the snapshot the base image names, so package versions do not drift
src=/etc/apt/sources.list.d/debian.sources
cp "$src" /tmp/debian.sources.orig
if [ -n "$APT_SNAPSHOT" ]; then
  sed -i -e "s|http://deb.debian.org/debian-security|http://snapshot.debian.org/archive/debian-security/$APT_SNAPSHOT|" \
         -e "s|http://deb.debian.org/debian\$|http://snapshot.debian.org/archive/debian/$APT_SNAPSHOT|" "$src"
fi
apt-get -q -o Acquire::Check-Valid-Until=false -o Acquire::Retries=5 update
apt-get -q -y -o Acquire::Retries=5 install --no-install-recommends $APT_PACKAGES
cp /tmp/debian.sources.orig "$src"

cd /tmp
curl -fsSL --retry 5 -o node.tar.xz "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-arm64.tar.xz"
echo "$NODE_SHA256  node.tar.xz" | sha256sum -c -
# headers, docs and man pages are left out: there is no compiler in the template
tar -xJf node.tar.xz -C /usr/local --strip-components=1 --no-same-owner \
  --exclude='*/include' --exclude='*/share' --exclude='*/CHANGELOG.md' --exclude='*/README.md' --exclude='*/LICENSE'
mkdir -p /usr/local/share/licenses/node /usr/local/share/licenses/bun
tar -xJf node.tar.xz -O "node-v$NODE_VERSION-linux-arm64/LICENSE" > /usr/local/share/licenses/node/LICENSE

curl -fsSL --retry 5 -o bun.zip "https://github.com/oven-sh/bun/releases/download/bun-v$BUN_VERSION/bun-linux-aarch64.zip"
echo "$BUN_SHA256  bun.zip" | sha256sum -c -
unzip -q -p bun.zip bun-linux-aarch64/bun > /usr/local/bin/bun
chmod 755 /usr/local/bin/bun
ln -s bun /usr/local/bin/bunx
echo "Bun $BUN_VERSION, MIT, https://github.com/oven-sh/bun/blob/bun-v$BUN_VERSION/LICENSE.md" > /usr/local/share/licenses/bun/NOTICE

useradd --create-home --uid 1000 --user-group --shell /bin/bash agent
install -d -o agent -g agent -m 755 /work

[ "$(node --version)" = "v$NODE_VERSION" ] && [ "$(bun --version)" = "$BUN_VERSION" ]
git --version; python3 --version; npm --version

apt-get clean
rm -rf /var/lib/apt/lists/* /var/log/apt /var/log/dpkg.log /var/log/alternatives.log /var/cache/debconf/*-old \
       /var/cache/ldconfig/aux-cache /root/.npm /root/.cache /tmp/*
EOS
}

# Runs as root with no network in a container of the template's own image: copies the container's
# root into a staging directory, writes the files Docker bind-mounts, and makes the ext4 from it.
recipe_image() { cat <<'EOS'
set -euo pipefail
umask 022
mkdir -p /stage/rootfs
tar -C / --one-file-system --exclude=./stage --exclude=./out --exclude=./.dockerenv --exclude='./tmp/*' -cf - . \
  | tar -C /stage/rootfs --numeric-owner -xpf -
cd /stage/rootfs
rm -f etc/hosts etc/hostname etc/resolv.conf
printf '127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n' > etc/hosts
echo moonpool > etc/hostname
: > etc/resolv.conf     # no NIC in the guest; the agent fills this in if it ever needs to
: > etc/machine-id
mkdir -p dev proc sys run tmp
chmod 1777 tmp
cd /

truncate -s "$DISK_SIZE" /stage/disk.img
E2FSPROGS_FAKE_TIME=$SOURCE_DATE_EPOCH mke2fs -q -F $MKFS_OPTS,hash_seed="$FS_UUID" -U "$FS_UUID" -L "$FS_LABEL" \
  -d /stage/rootfs /stage/disk.img
e2fsck -fn /stage/disk.img >/stage/fsck.log 2>&1 || { cat /stage/fsck.log; exit 1; }
dumpe2fs -h /stage/disk.img >/stage/dumpe2fs.txt 2>/dev/null
dumpe2fs /stage/disk.img 2>/dev/null | grep -c 'ITABLE_ZEROED' >/stage/zeroed_groups || true
dumpe2fs /stage/disk.img 2>/dev/null | grep -c '^Group [0-9]' >/stage/groups
debugfs -R 'stat /home/agent' /stage/disk.img 2>/dev/null | grep -q 'User: *1000 *Group: *1000' \
  || { echo '/home/agent is not owned by 1000:1000 in the image' >&2; exit 1; }
sha256sum /stage/disk.img | cut -d' ' -f1 >/stage/sha256

python3 - <<'PY'
import json, os, re, subprocess, time
def sh(c): return subprocess.run(c, shell=True, capture_output=True, text=True).stdout.strip()
env = os.environ
d = dict(l.split(':', 1) for l in open('/stage/dumpe2fs.txt') if ':' in l)
d = {k.strip(): v.strip() for k, v in d.items()}
bs = int(d['Block size'])
osr = dict(l.strip().split('=', 1) for l in open('/etc/os-release') if '=' in l)
st = os.stat('/stage/disk.img')
root = '/stage/rootfs'
nfiles = int(sh(f"find {root} -xdev -type f | wc -l")); ndirs = int(sh(f"find {root} -xdev -type d | wc -l"))
nlinks = int(sh(f"find {root} -xdev -type l | wc -l"))
pk = {}
for line in sh("dpkg-query -W -f '${Package} ${Version}\\n' " + env['APT_PACKAGES']).splitlines():
    n, v = line.split(' ', 1); pk[n] = v
meta = {
  'schema': 1,
  'name': env['TPL_NAME'],
  'input_hash': 'sha256:' + env['INPUT_HASH'],
  'built_at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
  'os': {'id': osr['ID'], 'codename': osr.get('VERSION_CODENAME'), 'version': open('/etc/debian_version').read().strip(),
         'pretty_name': osr['PRETTY_NAME'].strip('"'), 'arch': sh('dpkg --print-architecture'), 'libc': sh('ldd --version | head -1')},
  'tools': {'node': sh('node --version').lstrip('v'), 'npm': sh('npm --version'), 'bun': sh('bun --version'),
            'git': sh('git --version').split()[-1], 'python3': sh('python3 --version').split()[-1]},
  'inputs': {'base_image': env['BASE_IMAGE'], 'apt_snapshot': env['APT_SNAPSHOT'], 'apt_packages': pk,
             'node': {'version': env['NODE_VERSION'], 'sha256': env['NODE_SHA256'], 'file': f"node-v{env['NODE_VERSION']}-linux-arm64.tar.xz"},
             'bun': {'version': env['BUN_VERSION'], 'sha256': env['BUN_SHA256'], 'file': 'bun-linux-aarch64.zip'}},
  'user': {'name': 'agent', 'uid': 1000, 'gid': 1000, 'home': '/home/agent', 'shell': '/bin/bash'},
  'workdir': '/work',
  'disk': {'file': 'disk.img', 'format': 'raw', 'logical_bytes': st.st_size, 'allocated_bytes': st.st_blocks * 512,
           'sha256': open('/stage/sha256').read().strip()},
  'fs': {'type': 'ext4', 'label': d['Filesystem volume name'], 'uuid': d['Filesystem UUID'],
         'features': d['Filesystem features'].split(), 'default_mount_options': d['Default mount options'].split(),
         'block_size': bs, 'blocks': int(d['Block count']), 'free_blocks': int(d['Free blocks']),
         'used_bytes': (int(d['Block count']) - int(d['Free blocks'])) * bs,
         'inodes': int(d['Inode count']), 'free_inodes': int(d['Free inodes']), 'inode_size': int(d['Inode size']),
         'journal_blocks': int(d.get('Total journal blocks', d.get('Journal size', '0').rstrip('M') or 0)),
         'reserved_blocks': int(d['Reserved block count']),
         'itable_zeroed_groups': int(open('/stage/zeroed_groups').read()), 'groups': int(open('/stage/groups').read()),
         'mkfs': sh('mke2fs -V 2>&1 | head -1'), 'mkfs_options': env['MKFS_OPTS'] + f" -d <rootfs> disk.img ({env['DISK_SIZE']})",
         'fsck': 'clean (e2fsck -fn)'},
  'rootfs': {'files': nfiles, 'dirs': ndirs, 'symlinks': nlinks, 'apparent_bytes': int(sh(f"du -sxb {root} | cut -f1"))},
}
if env.get('PARENT_NAME'):
    meta['parent'] = {'name': env['PARENT_NAME'], 'input_hash': 'sha256:' + env['PARENT_HASH']}
if os.path.exists('/out/verify.json'):
    meta['workload'] = json.load(open('/out/verify.json'))
    os.remove('/out/verify.json')
json.dump(meta, open('/out/meta.json', 'w'), indent=2); open('/out/meta.json', 'a').write('\n')
print(json.dumps({k: meta[k] for k in ('name', 'input_hash', 'tools', 'disk', 'rootfs')}, indent=1))
PY
EOS
}

# Runs as agent with the network on: checkout at the pinned commit and install.
recipe_workload_install() { cat <<'EOS'
set -euo pipefail
umask 022
cd /work
git init -q repo
cd repo
git remote add origin "$WL_REPO"
git fetch -q --depth 1 origin "$WL_COMMIT"
git checkout -q --detach FETCH_HEAD
[ "$(git rev-parse HEAD)" = "$WL_COMMIT" ]
echo bun.lock >> .git/info/exclude     # generated from yarn.lock by the install below
env $WL_ENV $WL_INSTALL
rm -rf /home/agent/.npm /home/agent/.cache /tmp/*
git status --short
EOS
}

# Runs as agent with --network none. Proves the install is complete and times the commands.
recipe_workload_verify() { cat <<'EOS'
import json, os, subprocess, sys, time
E = os.environ
repo = '/work/repo'
env = dict(os.environ)
for kv in E['WL_ENV'].split(): k, v = kv.split('=', 1); env[k] = v
res = {'project': 'react-admin', 'license': 'MIT', 'repo': E['WL_REPO'], 'commit': E['WL_COMMIT'], 'path': repo,
       'env': E['WL_ENV'], 'verified': {'network': 'none', 'cpus': E.get('MP_CPUS'), 'memory': E.get('MP_MEMORY')}, 'commands': {}}
def out(c): return subprocess.run(c, shell=True, cwd=repo, capture_output=True, text=True).stdout.strip()
def run(name, cmd, expect_ok=True, record=True):
    t = time.time()
    p = subprocess.run(['bash', '-c', cmd], cwd=repo, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    dt = round(time.time() - t, 1)
    ok = (p.returncode == 0)
    tail = [l for l in p.stdout.splitlines() if l.strip()][-6:]
    print(f"[{name}] rc={p.returncode} {dt}s :: {cmd}", flush=True)
    if ok != expect_ok:
        print(p.stdout[-6000:]); sys.exit(f"{name}: expected {'success' if expect_ok else 'failure'}")
    if record: res['commands'][name] = {'cmd': cmd, 'cwd': repo, 'seconds': dt, 'exit_code': p.returncode}
    return p, dt
def summary(p): return [l.strip() for l in p.stdout.splitlines() if l.startswith(('Tests:', 'Test Suites:'))]
def clean(): return out('git status --porcelain') == ''

nets = sorted(os.listdir('/sys/class/net'))
assert nets == ['lo'], f"expected no network, found {nets}"
assert out('git rev-parse HEAD') == E['WL_COMMIT'] and clean(), 'checkout is not clean at the pinned commit'
res['lockfiles'] = {'yarn.lock': 'sha256:' + out('sha256sum yarn.lock | cut -d" " -f1'),
                    'bun.lock (generated, git-ignored)': 'sha256:' + out('sha256sum bun.lock | cut -d" " -f1')}
def count():
    return {'node_modules_files': int(out("find . -name node_modules -prune -print0 | xargs -0 -I{} find {} -type f | wc -l")),
            'node_modules_dirs': int(out("find . -name node_modules -prune -print0 | xargs -0 -I{} find {} -type d | wc -l")),
            'node_modules_symlinks': int(out("find . -name node_modules -prune -print0 | xargs -0 -I{} find {} -type l | wc -l")),
            'node_modules_unique_inodes': int(out("find . -name node_modules -prune -print0 | xargs -0 -I{} find {} -type f -printf '%i\\n' | sort -u | wc -l")),
            'root_node_modules_files': int(out("find node_modules -type f | wc -l")),
            'node_modules_apparent_bytes': int(out("find . -name node_modules -prune -print0 | du -scb --files0-from=- | tail -1 | cut -f1")),
            'tracked_files': int(out("git ls-files | wc -l")),
            'bun_cache_files': int(out("find /home/agent/.bun/install/cache -type f | wc -l"))}
res['counts'] = count()
assert res['counts']['node_modules_files'] >= 100000, res['counts']

run('install_check', E['WL_INSTALL_CHECK'])
run('typecheck', E['WL_TYPECHECK'])
p, _ = run('test', E['WL_TEST']); res['commands']['test']['result'] = summary(p)
run('build', E['WL_BUILD'])
res['commands']['build']['writes'] = {'files': int(out('find packages/ra-core/dist -type f | wc -l')), 'modifies': out('git status --porcelain').split('\n')}
res['commands']['build']['undo'] = 'git checkout packages/ra-core/package.json && rm -rf packages/ra-core/dist'
out(res['commands']['build']['undo']); assert clean()

# spike 3 patches
pa = {}
run('patch_pass_apply', 'git apply --check /patches/pass.patch && git apply /patches/pass.patch', record=False)
pa['files'] = out('git diff --name-only').split('\n')
_, a = run('patch_pass_typecheck', E['WL_TYPECHECK'], record=False)
p, b = run('patch_pass_test', E['WL_TEST'], record=False)
pa.update({'file': 'patches/pass.patch', 'apply': 'git apply patches/pass.patch', 'typecheck_seconds': a, 'test_seconds': b, 'test_result': summary(p), 'expect': 'typecheck and test pass'})
out('git apply -R /patches/pass.patch'); assert clean()
pf = {}
run('patch_fail_apply', 'git apply --check /patches/fail.patch && git apply /patches/fail.patch', record=False)
pf['files'] = out('git diff --name-only').split('\n')
_, a = run('patch_fail_typecheck', E['WL_TYPECHECK'], record=False)
p, b = run('patch_fail_test', E['WL_FAIL_TEST'], expect_ok=False, record=False)
p2, c = run('patch_fail_full_test', E['WL_TEST'], expect_ok=False, record=False)
pf.update({'file': 'patches/fail.patch', 'apply': 'git apply patches/fail.patch', 'typecheck_seconds': a, 'quick_test': E['WL_FAIL_TEST'], 'quick_test_seconds': b,
           'quick_test_result': summary(p), 'test_seconds': c, 'test_result': summary(p2),
           'failing': sorted(set(l.strip() for l in p.stdout.splitlines() if l.startswith('FAIL '))),
           'expect': 'typecheck passes; test exits 1'})
out('git apply -R /patches/fail.patch'); assert clean()
res['patches'] = {'pass': pa, 'fail': pf}

# a real install from the cache in the image, with no network (spike 1)
out("find . -name node_modules -prune -exec rm -rf {} +")
run('offline_reinstall', E['WL_INSTALL_CHECK'])
res['commands']['offline_reinstall']['note'] = 'after deleting every node_modules; links files from ~/.bun/install/cache'
after = count()
assert after['node_modules_files'] == res['counts']['node_modules_files'], (after, res['counts'])
run('offline_reinstall_test', E['WL_FAIL_TEST'], record=False)
assert clean()
json.dump(res, open('/tmp/verify.json', 'w'), indent=2)
EOS
}

patch_pass() { cat <<'EOS'
diff --git a/packages/ra-core/src/util/getValue.ts b/packages/ra-core/src/util/getValue.ts
index 43ed93b..0204bcc 100644
--- a/packages/ra-core/src/util/getValue.ts
+++ b/packages/ra-core/src/util/getValue.ts
@@ -1,7 +1,7 @@
 import get from 'lodash/get.js';

-export default (value, path) => {
-    if (typeof value === 'object') {
+export default (value: unknown, path: string) => {
+    if (typeof value === 'object' && value !== null) {
         return get(value, path);
     }

diff --git a/packages/ra-core/src/util/removeEmpty.ts b/packages/ra-core/src/util/removeEmpty.ts
index 14643b6..69f8748 100644
--- a/packages/ra-core/src/util/removeEmpty.ts
+++ b/packages/ra-core/src/util/removeEmpty.ts
@@ -1,9 +1,9 @@
 import { shallowEqual } from './shallowEqual';

-const isObject = obj =>
-    obj && Object.prototype.toString.call(obj) === '[object Object]';
+const isObject = (obj: unknown): boolean =>
+    !!obj && Object.prototype.toString.call(obj) === '[object Object]';

-const isEmpty = obj =>
+const isEmpty = (obj: unknown): boolean =>
     obj instanceof Date
         ? false
         : obj === '' ||
@@ -11,13 +11,10 @@ const isEmpty = obj =>
           obj === undefined ||
           shallowEqual(obj, {});

-const removeEmpty = object =>
+const removeEmpty = (object: Record<string, any>): Record<string, any> =>
     Object.keys(object).reduce((acc, key) => {
-        let child = object[key];
-
-        if (isObject(object[key])) {
-            child = removeEmpty(object[key]);
-        }
+        const value = object[key];
+        const child = isObject(value) ? removeEmpty(value) : value;

         return isEmpty(child) ? acc : { ...acc, [key]: child };
     }, {});
diff --git a/packages/ra-core/src/util/removeKey.ts b/packages/ra-core/src/util/removeKey.ts
index 3f12bfa..7af06df 100644
--- a/packages/ra-core/src/util/removeKey.ts
+++ b/packages/ra-core/src/util/removeKey.ts
@@ -1,13 +1,10 @@
-const removeKey = (target, path) =>
-    Object.keys(target).reduce((acc, key) => {
-        if (key !== path) {
-            return Object.assign({}, acc, { [key]: target[key] });
-        }
+const removeKey = (target: Record<string, any>, path: string) =>
+    Object.keys(target).reduce<Record<string, any>>(
+        (acc, key) => (key === path ? acc : { ...acc, [key]: target[key] }),
+        {}
+    );

-        return acc;
-    }, {});
-
-const deepRemoveKey = (target, path) => {
+const deepRemoveKey = (target: Record<string, any>, path: string) => {
     const paths = path.split('.');

     if (paths.length === 1) {
@@ -24,7 +21,7 @@ const deepRemoveKey = (target, path) => {
         return removeKey(target, deepKey);
     }

-    return Object.assign({}, target, { [deepKey]: deep });
+    return { ...target, [deepKey]: deep };
 };

 export default deepRemoveKey;
EOS
}

patch_fail() { cat <<'EOS'
diff --git a/packages/ra-core/src/util/removeEmpty.ts b/packages/ra-core/src/util/removeEmpty.ts
index 14643b6..c348255 100644
--- a/packages/ra-core/src/util/removeEmpty.ts
+++ b/packages/ra-core/src/util/removeEmpty.ts
@@ -9,6 +9,7 @@ const isEmpty = obj =>
         : obj === '' ||
           obj === null ||
           obj === undefined ||
+          obj === 0 ||
           shallowEqual(obj, {});

 const removeEmpty = object =>
diff --git a/packages/ra-core/src/util/removeKey.ts b/packages/ra-core/src/util/removeKey.ts
index 3f12bfa..b9036ad 100644
--- a/packages/ra-core/src/util/removeKey.ts
+++ b/packages/ra-core/src/util/removeKey.ts
@@ -20,10 +20,6 @@ const deepRemoveKey = (target, path) => {
     }
     const deep = deepRemoveKey(target[deepKey], paths.slice(1).join('.'));

-    if (Object.keys(deep).length === 0) {
-        return removeKey(target, deepKey);
-    }
-
     return Object.assign({}, target, { [deepKey]: deep });
 };

EOS
}

# ---- btrfs: the same root, staged in the template's container and made into an image in another --

# Runs as root with no network in a container of the template's own image: stages the root as
# recipe_image does, adds the btrfs layout, and writes everything of meta.json but the disk and
# the filesystem to /out/meta.partial.json.
recipe_stage_btrfs() { cat <<'EOS'
set -euo pipefail
umask 022
mkdir -p /stage/rootfs
tar -C / --one-file-system --exclude=./stage --exclude=./out --exclude=./.dockerenv --exclude='./tmp/*' -cf - . \
  | tar -C /stage/rootfs --numeric-owner -xpf -
cd /stage/rootfs
rm -f etc/hosts etc/hostname etc/resolv.conf
printf '127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n' > etc/hosts
echo moonpool > etc/hostname
: > etc/resolv.conf     # no NIC in the guest; the agent fills this in if it ever needs to
: > etc/machine-id
mkdir -p dev proc sys run tmp
chmod 1777 tmp
install -d -m 700 -o 0 -g 0 .moonpool                 # the agent's workspace state, on the root subvolume
install -d -m 755 -o 1000 -g 1000 "./$BTRFS_SUBVOL/.cache" "./$BTRFS_BUN_CACHE"
cd /

python3 - <<'PY'
import json, os, subprocess, time
def sh(c): return subprocess.run(c, shell=True, capture_output=True, text=True).stdout.strip()
env = os.environ
osr = dict(l.strip().split('=', 1) for l in open('/etc/os-release') if '=' in l)
root = '/stage/rootfs'
pk = {}
for line in sh("dpkg-query -W -f '${Package} ${Version}\\n' " + env['APT_PACKAGES']).splitlines():
    n, v = line.split(' ', 1); pk[n] = v
meta = {
  'schema': 1,
  'name': env['TPL_NAME'],
  'input_hash': 'sha256:' + env['INPUT_HASH'],
  'built_at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
  'os': {'id': osr['ID'], 'codename': osr.get('VERSION_CODENAME'), 'version': open('/etc/debian_version').read().strip(),
         'pretty_name': osr['PRETTY_NAME'].strip('"'), 'arch': sh('dpkg --print-architecture'), 'libc': sh('ldd --version | head -1')},
  'tools': {'node': sh('node --version').lstrip('v'), 'npm': sh('npm --version'), 'bun': sh('bun --version'),
            'git': sh('git --version').split()[-1], 'python3': sh('python3 --version').split()[-1]},
  'inputs': {'base_image': env['BASE_IMAGE'], 'apt_snapshot': env['APT_SNAPSHOT'], 'apt_packages': pk,
             'node': {'version': env['NODE_VERSION'], 'sha256': env['NODE_SHA256'], 'file': f"node-v{env['NODE_VERSION']}-linux-arm64.tar.xz"},
             'bun': {'version': env['BUN_VERSION'], 'sha256': env['BUN_SHA256'], 'file': 'bun-linux-aarch64.zip'},
             'mkfs_image': env['TOOLS_IMAGE'], 'mkfs_apt_snapshot': env['TOOLS_APT_SNAPSHOT']},
  'user': {'name': 'agent', 'uid': 1000, 'gid': 1000, 'home': '/home/agent', 'shell': '/bin/bash'},
  'workdir': '/work',
  # what a command in this template must have set for the layout to hold
  'env': {'BUN_INSTALL_CACHE_DIR': env['BTRFS_BUN_CACHE']},
  'rootfs': {'files': int(sh(f"find {root} -xdev -type f | wc -l")), 'dirs': int(sh(f"find {root} -xdev -type d | wc -l")),
             'symlinks': int(sh(f"find {root} -xdev -type l | wc -l")),
             'hardlinked_files': int(sh(f"find {root} -xdev -type f -links +1 | wc -l")),
             'apparent_bytes': int(sh(f"du -sxb {root} | cut -f1"))},
}
if env.get('PARENT_NAME'):
    meta['parent'] = {'name': env['PARENT_NAME'], 'input_hash': 'sha256:' + env['PARENT_HASH']}
if os.path.exists('/out/verify.json'):
    meta['workload'] = json.load(open('/out/verify.json'))
    os.remove('/out/verify.json')
json.dump(meta, open('/out/meta.partial.json', 'w'), indent=2)
PY
EOS
}

# Provisions the container that runs mkfs.btrfs (root, network on).
recipe_tools() { cat <<'EOS'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
src=/etc/apt/sources.list.d/debian.sources
sed -i -e "s|http://deb.debian.org/debian-security|http://snapshot.debian.org/archive/debian-security/$TOOLS_APT_SNAPSHOT|" \
       -e "s|http://deb.debian.org/debian\$|http://snapshot.debian.org/archive/debian/$TOOLS_APT_SNAPSHOT|" "$src"
apt-get -q -o Acquire::Check-Valid-Until=false -o Acquire::Retries=5 update
apt-get -q -y -o Acquire::Retries=5 install --no-install-recommends btrfs-progs python3
mkfs.btrfs --version
EOS
}

# Runs as root with no network in the tools container, the staged root arriving as a tar stream on
# stdin. No mount and no privileges: mkfs.btrfs writes the tree into the image itself.
recipe_btrfs() { cat <<'EOS'
set -euo pipefail
umask 022
mkdir -p /stage
tar -C /stage --numeric-owner -xpf -
cat >/dev/null          # whatever padding follows the archive, so the sender is not cut off
root=/stage/rootfs
# mkfs.btrfs --rootdir sizes the filesystem from its own estimate of the tree, which counts a
# hard-linked file once per name and a node per inode, and silently grows the image past the size it
# was given (13.9 GB for the workload's 2 GB). So: make it as small as it can be, then grow it,
# offline, to exactly DISK_SIZE.
: >/stage/disk.img
mkfs.btrfs -q $MKFS_BTRFS_OPTS -U "$FS_UUID" -L "$FS_LABEL" --rootdir "$root" --subvol "$BTRFS_SUBVOL" --shrink /stage/disk.img
want=$(numfmt --from=iec "$DISK_SIZE")
[ "$(stat -c %s /stage/disk.img)" -le "$want" ] || { echo "the tree needs $(stat -c %s /stage/disk.img) bytes, more than DISK_SIZE=$DISK_SIZE" >&2; exit 1; }
truncate -s "$want" /stage/disk.img
btrfs filesystem resize --offline max /stage/disk.img >/stage/resize.log 2>&1 || { cat /stage/resize.log; exit 1; }
btrfs check /stage/disk.img >/stage/check.log 2>&1 || { cat /stage/check.log; exit 1; }
btrfs inspect-internal dump-super /stage/disk.img >/stage/super.txt
btrfs inspect-internal dump-tree -t root /stage/disk.img >/stage/roots.txt
# grep stops at the first match and the dump, cut off, must not fail the pipeline
{ btrfs inspect-internal dump-tree -t 256 /stage/disk.img 2>/dev/null || true; } | grep -m1 -A3 'item 0 key (256 INODE_ITEM 0)' >/stage/subvol-inode.txt
grep -q 'ROOT_REF 256' /stage/roots.txt && grep -q "name $BTRFS_SUBVOL\$" /stage/roots.txt \
  || { echo "/$BTRFS_SUBVOL is not subvolume 256 in the image" >&2; exit 1; }
grep -q 'uid 1000 gid 1000' /stage/subvol-inode.txt \
  || { echo "/$BTRFS_SUBVOL is not owned by 1000:1000 in the image" >&2; cat /stage/subvol-inode.txt >&2; exit 1; }
sha256sum /stage/disk.img | cut -d' ' -f1 >/stage/sha256

python3 - <<'PY'
import json, os, re, subprocess
def sh(c): return subprocess.run(c, shell=True, capture_output=True, text=True).stdout.strip()
env = os.environ
root = '/stage/rootfs'
meta = json.load(open('/out/meta.partial.json'))
# the tree that reached this container is the one that was staged, hard links included
got = {'files': int(sh(f"find {root} -xdev -type f | wc -l")), 'dirs': int(sh(f"find {root} -xdev -type d | wc -l")),
       'symlinks': int(sh(f"find {root} -xdev -type l | wc -l")),
       'hardlinked_files': int(sh(f"find {root} -xdev -type f -links +1 | wc -l"))}
want = {k: meta['rootfs'][k] for k in got}
assert got == want, f"the staged root changed on the way to mkfs: {got} != {want}"
txt = open('/stage/super.txt').read()
sup = dict(re.findall(r'^([\w.]+)\t+(\S+)', txt, re.M))
def flagset(name):
    m = re.search(r'^' + name + r'\t+\S+\n((?:\t+.*\n)+)', txt, re.M)
    return re.findall(r'[A-Z][A-Z0-9_]+', m.group(1)) if m else []
flags = flagset('incompat_flags')
used = int(sup['bytes_used'])
# a tree whose hard links were written as copies would not fit in its apparent size
assert used < meta['rootfs']['apparent_bytes'] * 1.25 + (64 << 20), (used, meta['rootfs']['apparent_bytes'])
st = os.stat('/stage/disk.img')
assert int(sup['total_bytes']) == st.st_size == int(sup['dev_item.total_bytes']), (sup['total_bytes'], st.st_size)
meta['disk'] = {'file': 'disk.img', 'format': 'raw', 'logical_bytes': st.st_size, 'allocated_bytes': st.st_blocks * 512,
                'sha256': open('/stage/sha256').read().strip()}
meta['fs'] = {'type': 'btrfs', 'label': sup['label'], 'uuid': sup['fsid'],
              'features': flags, 'compat_ro_features': flagset('compat_ro_flags'), 'mixed_block_groups': 'MIXED_GROUPS' in flags,
              'checksum': re.sub(r'.*\((.*)\)', r'\1', re.search(r'^csum_type\t+(.*)$', txt, re.M).group(1)),
              'sector_size': int(sup['sectorsize']), 'node_size': int(sup['nodesize']),
              'total_bytes': int(sup['total_bytes']), 'used_bytes': used, 'allocated_chunk_bytes': int(sup['dev_item.bytes_used']),
              'subvolumes': [{'path': '/' + env['BTRFS_SUBVOL'], 'id': 256, 'owner': '1000:1000'}],
              'layout': {'workspace': '/' + env['BTRFS_SUBVOL'], 'bun_cache': env['BTRFS_BUN_CACHE'],
                         'state': '/.moonpool (root subvolume, 0700 root)'},
              'mkfs': sh('mkfs.btrfs --version | head -1'),
              'mkfs_options': f"{env['MKFS_BTRFS_OPTS']} --rootdir <rootfs> --subvol {env['BTRFS_SUBVOL']} --shrink disk.img; "
                              f"truncate to {env['DISK_SIZE']}; btrfs filesystem resize --offline max",
              'fsck': 'clean (btrfs check)'}
order = ('schema', 'name', 'input_hash', 'built_at', 'os', 'tools', 'inputs', 'user', 'workdir', 'env', 'disk', 'fs', 'rootfs', 'parent', 'workload')
meta = {k: meta[k] for k in order if k in meta}
json.dump(meta, open('/out/meta.json', 'w'), indent=2); open('/out/meta.json', 'a').write('\n')
os.remove('/out/meta.partial.json')
print(json.dumps({k: meta[k] for k in ('name', 'input_hash', 'tools', 'disk', 'fs', 'rootfs')}, indent=1))
PY
EOS
}

# Runs as root with the network on: the two agent CLIs, global, at the pinned versions.
recipe_agents_install() { cat <<'EOS'
set -euo pipefail
umask 022
for p in "@anthropic-ai/claude-code@$CLAUDE_CODE_VERSION $CLAUDE_CODE_INTEGRITY" "@openai/codex@$CODEX_VERSION $CODEX_INTEGRITY"; do
  set -- $p
  got=$(npm view "$1" dist.integrity)
  [ "$got" = "$2" ] || { echo "$1: the registry's integrity is $got, not the pinned $2" >&2; exit 1; }
done
npm install -g --no-audit --no-fund --loglevel=error \
  "@anthropic-ai/claude-code@$CLAUDE_CODE_VERSION" "@openai/codex@$CODEX_VERSION"
rm -rf /root/.npm /root/.cache /tmp/*
EOS
}

# Runs as agent with --network none: both CLIs start without a network.
recipe_agents_verify() { cat <<'EOS'
set -euo pipefail
c=$(claude --version); x=$(codex --version)
case "$c" in "$CLAUDE_CODE_VERSION"*) ;; *) echo "claude --version says: $c" >&2; exit 1 ;; esac
case "$x" in *"$CODEX_VERSION"*) ;; *) echo "codex --version says: $x" >&2; exit 1 ;; esac
printf '%s\n%s\n' "$c" "$x"
EOS
}

# Runs as root with the network on: fetch the pinned fx tarball, check its hash, install to /usr/local/bin.
recipe_fx_install() { cat <<'EOS'
set -euo pipefail
umask 022
url="https://releases.fx.sh/$FX_VERSION/fx-linux-aarch64.tar.gz"
curl -fsSL "$url" -o /tmp/fx.tar.gz
got=$(sha256sum /tmp/fx.tar.gz | cut -d' ' -f1)
[ "$got" = "$FX_LINUX_AARCH64_SHA256" ] || { echo "fx tarball sha256 is $got, not the pinned $FX_LINUX_AARCH64_SHA256" >&2; exit 1; }
tar -xzf /tmp/fx.tar.gz -C /tmp fx
install -m 0755 /tmp/fx /usr/local/bin/fx
rm -f /tmp/fx.tar.gz /tmp/fx
EOS
}

# Runs as agent with --network none: fx starts and prints its version without a network.
recipe_fx_verify() { cat <<'EOS'
set -euo pipefail
export FX_AUTO_UPGRADE=0 HOME=/home/agent
v=$(fx --version 2>&1 | head -1)
case "$v" in *"${FX_VERSION#v}"*) ;; *) echo "fx --version says: $v" >&2; exit 1 ;; esac
printf '%s\n' "$v"
EOS
}

# The workload's checks, with bun's cache where this filesystem's layout puts it.
wl_verify() {
  if [ "$MP_FS" = btrfs ]; then
    recipe_workload_verify | sed -e "s|/home/agent/.bun/install/cache|$BTRFS_BUN_CACHE|g" -e "s|~/.bun/install/cache|$BTRFS_BUN_CACHE|g"
  else
    recipe_workload_verify
  fi
}

# ---- input hashes ------------------------------------------------------------------------------
HASH_BASE=$( { printf '%s\n' "$BASE_IMAGE" "$APT_SNAPSHOT" "$APT_PACKAGES" "$NODE_VERSION" "$NODE_SHA256" "$BUN_VERSION" \
                 "$BUN_SHA256" "$DISK_SIZE" "$MKFS_OPTS" "$SOURCE_DATE_EPOCH"; recipe_base; recipe_image; } | sha256)
HASH_WL=$( { printf '%s\n' "$HASH_BASE" "$WL_REPO" "$WL_COMMIT" "$WL_ENV" "$WL_INSTALL" "$WL_INSTALL_CHECK" "$WL_TYPECHECK" \
               "$WL_TEST" "$WL_BUILD" "$WL_FAIL_TEST"; recipe_workload_install; recipe_workload_verify; patch_pass; patch_fail; } | sha256)
if [ "$MP_FS" = btrfs ]; then
  HASH_BASE=$( { printf '%s\n' "$BASE_IMAGE" "$APT_SNAPSHOT" "$APT_PACKAGES" "$NODE_VERSION" "$NODE_SHA256" "$BUN_VERSION" \
                   "$BUN_SHA256" "$DISK_SIZE" btrfs "$MKFS_BTRFS_OPTS" "$BTRFS_SUBVOL" "$BTRFS_BUN_CACHE" "$TOOLS_IMAGE" \
                   "$TOOLS_APT_SNAPSHOT"; recipe_base; recipe_stage_btrfs; recipe_tools; recipe_btrfs; } | sha256)
  HASH_WL=$( { printf '%s\n' "$HASH_BASE" "$WL_REPO" "$WL_COMMIT" "$WL_ENV" "$WL_INSTALL" "$WL_INSTALL_CHECK" "$WL_TYPECHECK" \
                 "$WL_TEST" "$WL_BUILD" "$WL_FAIL_TEST"; recipe_workload_install; wl_verify; patch_pass; patch_fail; } | sha256)
fi
HASH_AG=$( { printf '%s\n' "$HASH_BASE" "$CLAUDE_CODE_VERSION" "$CLAUDE_CODE_INTEGRITY" "$CODEX_VERSION" "$CODEX_INTEGRITY"
               recipe_agents_install; recipe_agents_verify; } | sha256)
HASH_FX=$( { printf '%s\n' "$HASH_BASE" "$FX_VERSION" "$FX_LINUX_AARCH64_SHA256"; recipe_fx_install; recipe_fx_verify; } | sha256)
# MP_HASH_ONLY=1: print the names and input hashes this run would build, and stop.
if [ "${MP_HASH_ONLY:-0}" = 1 ]; then printf '%s sha256:%s\n' "$T_BASE" "$HASH_BASE" "$T_WL" "$HASH_WL" "$T_AG" "$HASH_AG" "$T_FX" "$HASH_FX"; exit 0; fi
uuid_of() { printf '%s' "$1" | sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12}).*/\1-\2-\3-\4-\5/'; }

PIN_ENV=(-e BASE_IMAGE="$BASE_IMAGE" -e APT_SNAPSHOT="$APT_SNAPSHOT" -e APT_PACKAGES="$APT_PACKAGES"
         -e NODE_VERSION="$NODE_VERSION" -e NODE_SHA256="$NODE_SHA256" -e BUN_VERSION="$BUN_VERSION" -e BUN_SHA256="$BUN_SHA256"
         -e DISK_SIZE="$DISK_SIZE" -e MKFS_OPTS="$MKFS_OPTS" -e SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH"
         -e MP_CPUS="$MP_CPUS" -e MP_MEMORY="$MP_MEMORY"
         -e MKFS_BTRFS_OPTS="$MKFS_BTRFS_OPTS" -e BTRFS_SUBVOL="$BTRFS_SUBVOL" -e BTRFS_BUN_CACHE="$BTRFS_BUN_CACHE"
         -e TOOLS_IMAGE="$TOOLS_IMAGE" -e TOOLS_APT_SNAPSHOT="$TOOLS_APT_SNAPSHOT")
WL_ENVS=(-e WL_REPO="$WL_REPO" -e WL_COMMIT="$WL_COMMIT" -e WL_ENV="$WL_ENV" -e WL_INSTALL="$WL_INSTALL"
         -e WL_INSTALL_CHECK="$WL_INSTALL_CHECK" -e WL_TYPECHECK="$WL_TYPECHECK" -e WL_TEST="$WL_TEST" -e WL_BUILD="$WL_BUILD"
         -e WL_FAIL_TEST="$WL_FAIL_TEST")

# make_image <docker-image> <template-name> <input-hash> [parent-name parent-hash]
make_image() {
  local dir="$OUT/$2"
  mkdir -p "$dir"
  log "$2: making the $MP_FS image"
  local ident=(-e TPL_NAME="$2" -e INPUT_HASH="$3" -e FS_UUID="$(uuid_of "$3")" -e FS_LABEL="$2"
               -e PARENT_NAME="${4:-}" -e PARENT_HASH="${5:-}")
  if [ "$MP_FS" = btrfs ]; then
    recipe_stage_btrfs | "$DOCKER" run -i --name "$RUN-stage" "${LIMITS[@]}" --network none --user 0:0 -w / -v "$dir:/out" \
      "${PIN_ENV[@]}" "${ident[@]}" "$1" bash -s
    # The staged root goes to the tools container as a tar stream (owners and hard links kept), and
    # the image is made there, in a container with the name the copy below expects.
    "$DOCKER" cp "$RUN-stage:/stage/rootfs" - | "$DOCKER" run -i --name "$RUN-image" "${LIMITS[@]}" --network none --user 0:0 -w / \
      -v "$dir:/out" "${PIN_ENV[@]}" "${ident[@]}" "$IMG_TOOLS" bash -c "$(recipe_btrfs)" \
      || { echo "$2: mkfs container failed: $("$DOCKER" inspect --format 'exit {{.State.ExitCode}}, OOM-killed {{.State.OOMKilled}}' "$RUN-image" 2>&1)" >&2; exit 1; }
    "$DOCKER" rm -f "$RUN-stage" >/dev/null
  else
    recipe_image | "$DOCKER" run -i --name "$RUN-image" "${LIMITS[@]}" --network none --user 0:0 -w / -v "$dir:/out" \
      "${PIN_ENV[@]}" "${ident[@]}" "$1" bash -s
  fi
  # The image leaves the container as a stream and the host's dd makes it sparse again. Written
  # through a macOS bind mount, the holes of an 8 GiB image come out as 6 GB of real zeros. The
  # second pass, from a file in whole 1 MiB blocks, is what APFS stores most compactly: the piped
  # copy alone took 25% more space, and 4 KiB blocks took several times more.
  "$DOCKER" cp "$RUN-image:/stage/disk.img" - | tar -xOf - | dd of="$dir/disk.img.stream" bs=1048576 conv=sparse 2>/dev/null
  "$DOCKER" rm -f "$RUN-image" >/dev/null
  dd if="$dir/disk.img.stream" of="$dir/disk.img.partial" bs=1048576 conv=sparse 2>/dev/null
  rm -f "$dir/disk.img.stream"
  [ "$(wc -c < "$dir/disk.img.partial" | tr -d ' ')" = "$(sed -n 's/.*"logical_bytes": \([0-9]*\).*/\1/p' "$dir/meta.json")" ] \
    || { echo "disk.img has the wrong size after the copy" >&2; exit 1; }
  mv "$dir/disk.img.partial" "$dir/disk.img"
  log "$2: $(du -h "$dir/disk.img" | cut -f1) on disk, $(ls -lh "$dir/disk.img" | awk '{print $5}') logical, in $dir"
}

# ---- build -------------------------------------------------------------------------------------
log "node22: provisioning ($BASE_IMAGE)"
recipe_base | "$DOCKER" run -i --name "$RUN-base" "${LIMITS[@]}" --user 0:0 "${PIN_ENV[@]}" "$BASE_IMAGE" bash -s
"$DOCKER" commit "$RUN-base" "$IMG_BASE" >/dev/null
"$DOCKER" rm -f "$RUN-base" >/dev/null

if [ "$MP_FS" = btrfs ]; then
  log "btrfs tools: provisioning ($TOOLS_IMAGE)"
  recipe_tools | "$DOCKER" run -i --name "$RUN-tools" "${LIMITS[@]}" --user 0:0 -e TOOLS_APT_SNAPSHOT="$TOOLS_APT_SNAPSHOT" "$TOOLS_IMAGE" bash -s
  "$DOCKER" commit "$RUN-tools" "$IMG_TOOLS" >/dev/null
  "$DOCKER" rm -f "$RUN-tools" >/dev/null
fi

if [ "$WHAT" = node22 ] || [ "$WHAT" = all ]; then make_image "$IMG_BASE" "$T_BASE" "$HASH_BASE"; fi

if [ "$WHAT" = node22-workload ] || [ "$WHAT" = all ]; then
  WDIR="$OUT/$T_WL"
  mkdir -p "$WDIR/patches"
  patch_pass > "$WDIR/patches/pass.patch"
  patch_fail > "$WDIR/patches/fail.patch"

  log "$T_WL: checkout and install ($WL_REPO @ $WL_COMMIT)"
  recipe_workload_install | "$DOCKER" run -i --name "$RUN-wl" "${LIMITS[@]}" --user 1000:1000 -e HOME=/home/agent -w /work \
    "${WL_ENVS[@]}" "$IMG_BASE" bash -s
  "$DOCKER" commit "$RUN-wl" "$IMG_WL" >/dev/null
  "$DOCKER" rm -f "$RUN-wl" >/dev/null

  # A throwaway container: what the checks write (caches, build output) does not reach the template.
  log "$T_WL: offline verification (--network none)"
  "$DOCKER" create -i --name "$RUN-verify" "${LIMITS[@]}" --network none --user 1000:1000 -e HOME=/home/agent -w /work/repo \
    "${PIN_ENV[@]}" "${WL_ENVS[@]}" "$IMG_WL" python3 - >/dev/null
  "$DOCKER" cp "$WDIR/patches" "$RUN-verify:/patches"
  wl_verify | "$DOCKER" start -ai "$RUN-verify"
  "$DOCKER" cp "$RUN-verify:/tmp/verify.json" "$WDIR/verify.json"
  "$DOCKER" rm -f "$RUN-verify" >/dev/null

  make_image "$IMG_WL" "$T_WL" "$HASH_WL" "$T_BASE" "$HASH_BASE"
fi

if [ "$WHAT" = node22-agents ]; then
  AG_ENVS=(-e CLAUDE_CODE_VERSION="$CLAUDE_CODE_VERSION" -e CLAUDE_CODE_INTEGRITY="$CLAUDE_CODE_INTEGRITY"
           -e CODEX_VERSION="$CODEX_VERSION" -e CODEX_INTEGRITY="$CODEX_INTEGRITY")
  log "$T_AG: installing claude-code $CLAUDE_CODE_VERSION and codex $CODEX_VERSION"
  recipe_agents_install | "$DOCKER" run -i --name "$RUN-ag" "${LIMITS[@]}" --user 0:0 "${AG_ENVS[@]}" "$IMG_BASE" bash -s
  "$DOCKER" commit "$RUN-ag" "$IMG_AG" >/dev/null
  "$DOCKER" rm -f "$RUN-ag" >/dev/null

  log "$T_AG: offline verification (--network none)"
  recipe_agents_verify | "$DOCKER" run -i --rm --name "$RUN-agverify" "${LIMITS[@]}" --network none --user 1000:1000 \
    -e HOME=/home/agent -w /home/agent "${AG_ENVS[@]}" "$IMG_AG" bash -s

  make_image "$IMG_AG" "$T_AG" "$HASH_AG" "$T_BASE" "$HASH_BASE"
  # The pins go into meta.json here, not in the image recipe, whose text is part of node22's hash.
  "$DOCKER" run -i --rm --name "$RUN-agmeta" --network none --user 0:0 -v "$OUT/$T_AG:/out" "${AG_ENVS[@]}" "$IMG_AG" python3 - <<'PY'
import json, os
E = os.environ
m = json.load(open('/out/meta.json'))
m['agents'] = {'@anthropic-ai/claude-code': {'version': E['CLAUDE_CODE_VERSION'], 'integrity': E['CLAUDE_CODE_INTEGRITY']},
               '@openai/codex': {'version': E['CODEX_VERSION'], 'integrity': E['CODEX_INTEGRITY']}}
json.dump(m, open('/out/meta.json', 'w'), indent=1)
open('/out/meta.json', 'a').write('\n')
PY
fi

if [ "$WHAT" = node22-fx ]; then
  FX_ENVS=(-e FX_VERSION="$FX_VERSION" -e FX_LINUX_AARCH64_SHA256="$FX_LINUX_AARCH64_SHA256")
  log "$T_FX: installing fx $FX_VERSION"
  recipe_fx_install | "$DOCKER" run -i --name "$RUN-fx" "${LIMITS[@]}" --user 0:0 "${FX_ENVS[@]}" "$IMG_BASE" bash -s
  "$DOCKER" commit "$RUN-fx" "$IMG_FX" >/dev/null
  "$DOCKER" rm -f "$RUN-fx" >/dev/null

  log "$T_FX: offline verification (--network none)"
  recipe_fx_verify | "$DOCKER" run -i --rm --name "$RUN-fxverify" "${LIMITS[@]}" --network none --user 1000:1000 \
    -e HOME=/home/agent -w /home/agent "${FX_ENVS[@]}" "$IMG_FX" bash -s

  make_image "$IMG_FX" "$T_FX" "$HASH_FX" "$T_BASE" "$HASH_BASE"
  "$DOCKER" run -i --rm --name "$RUN-fxmeta" --network none --user 0:0 -v "$OUT/$T_FX:/out" "${FX_ENVS[@]}" "$IMG_FX" python3 - <<'PY'
import json, os
E = os.environ
m = json.load(open('/out/meta.json'))
m['agents'] = {'fx': {'version': E['FX_VERSION'], 'sha256': E['FX_LINUX_AARCH64_SHA256'],
                      'source': 'https://releases.fx.sh/%s/fx-linux-aarch64.tar.gz' % E['FX_VERSION']}}
json.dump(m, open('/out/meta.json', 'w'), indent=1)
open('/out/meta.json', 'a').write('\n')
PY
fi

log "done: $OUT"
