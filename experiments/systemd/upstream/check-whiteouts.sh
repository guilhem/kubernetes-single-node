#!/usr/bin/env bash
# Run as root in a disposable Linux VM with overlayfs and kernel 6.13 or later.
set -euo pipefail

if [[ $EUID != 0 || $# != 1 ]]; then
    echo "Usage: sudo bash check-whiteouts.sh SYSTEMD_BUILD_DIRECTORY" >&2
    exit 2
fi
build=$(realpath "$1")
for tool in systemd-pull systemd-mstack; do test -x "$build/$tool"; done

work=$(mktemp -d "${TMPDIR:-/var/tmp}/oci-whiteouts.XXXXXXXX")
registry=$(basename "$work" | tr '[:upper:]' '[:lower:]')
config="/run/systemd/oci-registry/registry.$registry.oci-registry"
config_created=0
mountpoint="$work/mount"
cleanup() {
    if mountpoint -q "$mountpoint"; then umount "$mountpoint"; fi
    if (( config_created )); then rm -f "$config"; fi
    # The importer sets the immutable bit on an ext4 layer and on its image directory.
    for image in "$work"/{fresh,legacy}/{.oci-*,probe.mstack}; do
        if [[ -d $image ]]; then chattr -i "$image"; fi
    done
    rm -rf "$work"
}
trap cleanup EXIT

mkdir -p "$work"/{lower,upper}/etc/{opaque,late-dir,early-dir,inferred-dir} \
    "$work"/v2/probe/{manifests,blobs} "$mountpoint"
touch "$work"/lower/etc/{removed,opaque/lower,opaque/sibling,late-dir/lower,early-dir/lower,inferred-dir/lower}
touch "$work"/upper/etc/{.wh.removed,opaque/.wh..wh..opq,opaque/.wh.lower,opaque/upper}
touch "$work"/upper/etc/{.wh.late,.wh.early,.wh.late-dir,.wh.early-dir,.wh.inferred-dir,.wh.hardlink}
touch "$work"/upper/etc/{late-dir/upper,early-dir/upper,inferred-dir/upper}
echo "replacement" >"$work/upper/etc/late"
echo "replacement" >"$work/upper/etc/early"
ln "$work/upper/etc/early" "$work/upper/etc/hardlink"
echo "visible" >"$work/upper/etc/keep"

tar --numeric-owner -C "$work/lower" -czf "$work/lower.tar.gz" .
tar --numeric-owner -C "$work/upper" --no-recursion -czf "$work/upper.tar.gz" \
    etc etc/{keep,.wh.removed,opaque,opaque/.wh..wh..opq,opaque/.wh.lower,opaque/upper} \
    etc/{late,.wh.late,.wh.early,early,late-dir,late-dir/upper,.wh.late-dir} \
    etc/{.wh.early-dir,early-dir,early-dir/upper,.wh.inferred-dir,inferred-dir/upper,.wh.hardlink,hardlink}
if [[ -x $build/systemd-import ]]; then
    "$build/systemd-import" --direct --btrfs-subvol=no tar "$work/upper.tar.gz" "$work/plain"
    test -f "$work/plain/etc/.wh.removed"
    test -f "$work/plain/etc/opaque/.wh..wh..opq"
    echo "plain tar: both literal filenames preserved"
fi
blobs="$work/v2/probe/blobs"
manifest="$work/v2/probe/manifests/latest"
python3 - "$work" "$blobs" "$manifest" <<'PY'
import hashlib
import json
import os
import sys
from pathlib import Path

work, blobs, manifest = map(Path, sys.argv[1:])
layers = []
for name in ("lower", "upper"):
    archive = work / f"{name}.tar.gz"
    digest = "sha256:" + hashlib.sha256(archive.read_bytes()).hexdigest()
    os.link(archive, blobs / digest)
    layers.append({"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip",
                   "digest": digest, "size": archive.stat().st_size})
manifest.write_text(json.dumps({"schemaVersion": 2,
                                "mediaType": "application/vnd.oci.image.manifest.v1+json",
                                "layers": layers}))
PY

mkdir -p /run/systemd/oci-registry
python3 - "$config" "$work" <<'PY'
import json
import sys
with open(sys.argv[1], "x") as f:
    json.dump({"defaultProtocol": "file", "overrideRegistry": sys.argv[2]}, f)
PY
config_created=1

for cache in fresh legacy; do
    root="$work/$cache"
    mkdir "$root"
    if [[ $cache == legacy ]]; then
        # Older importers cached the literal OCI marker files under this digest.
        upper_digest=$(sha256sum "$work/upper.tar.gz" | cut -d' ' -f1)
        cp -a "$work/upper" "$root/.oci-sha256:$upper_digest"
    fi
    "$build/systemd-pull" --image-root="$root" --read-only --btrfs-subvol=no \
        oci "$registry/probe:latest" probe
    "$build/systemd-mstack" --mount --read-only "$root/probe.mstack" "$mountpoint"

    python3 - "$cache" "$mountpoint" <<'PY'
import sys
from pathlib import Path

cache, root = sys.argv[1], Path(sys.argv[2])
expected = {"etc/removed": False, "etc/.wh.removed": False, "etc/opaque/lower": False,
            "etc/opaque/sibling": False, "etc/opaque/.wh..wh..opq": False, "etc/opaque/.wh.lower": False,
            "etc/opaque/upper": True, "etc/keep": True, "etc/early": True, "etc/late": True,
            "etc/hardlink": True}
for directory in ("early-dir", "late-dir", "inferred-dir"):
    expected[f"etc/{directory}/lower"] = False
    expected[f"etc/{directory}/upper"] = True
ok = True
for path, want in expected.items():
    found = (root / path).exists()
    print(f"{cache}: {path} exists={found}, expected={want}")
    ok &= found == want
for name in ("early", "late"):
    path = root / "etc" / name
    match = path.is_file() and path.read_text() == "replacement\n"
    print(f"{cache}: {name} has replacement contents={match}")
    ok &= match
dest, src = root / "etc/hardlink", root / "etc/early"
linked = dest.is_file() and src.is_file() and dest.samefile(src)
print(f"{cache}: hardlink shares the replacement inode={linked}")
ok &= linked
sys.exit(0 if ok else 1)
PY
    "$build/systemd-mstack" --umount "$mountpoint"
done
