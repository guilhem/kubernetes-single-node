#!/usr/bin/env bash
set -euo pipefail
[[ $# == 1 && ! -e $1 ]] || { echo 'Usage: build.sh NEW_OUTPUT_DIRECTORY' >&2; exit 2; }
dest=$(realpath -m "$1")
lab=$(cd "$(dirname "$0")" && pwd)
runtime="$lab/../runner/crates/runtime"
if [[ ! -f "$runtime/Cargo.toml" || ! -f "$runtime/Cargo.lock" ]]; then
    echo "oci-systemd submodule is missing. Initialize it from the lab root with 'git submodule update --init experiments/systemd/runner'." >&2
    exit 1
fi
root=$(mktemp -d "${TMPDIR:?Set TMPDIR to a disk-backed scratch directory}/rn-systemd-build.XXXXXX")
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$dest"
command -v "${PROTOC:-protoc}" >/dev/null || { echo 'Install protoc or set PROTOC to its path.' >&2; exit 1; }
git init -q "$root/rusternetes"
git -C "$root/rusternetes" fetch -q --depth=1 https://github.com/calfonso/rusternetes.git e1469c06933c7e50015aa9b1c52d2e9f47976fa5
git -C "$root/rusternetes" checkout -q --detach FETCH_HEAD
git -C "$root/rusternetes" apply "$lab/../../rusternetes/podman-cold-recovery.patch"
git -C "$root/rusternetes" apply "$lab/embedded-systemd.patch"
mkdir "$root/systemd-runner-runtime"
cp -a "$runtime/Cargo.toml" "$runtime/Cargo.lock" "$runtime/src" "$root/systemd-runner-runtime/"
export CARGO_TARGET_DIR="$root/target"
export CARGO_PROFILE_RELEASE_OPT_LEVEL=s CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=8
export CARGO_NET_GIT_FETCH_WITH_CLI=true
for package in rusternetes systemd-runner-runtime; do
    cargo fetch --locked --manifest-path "$root/$package/Cargo.toml"
done
cargo build --offline --locked --release -j "${JOBS:-4}" -p rusternetes --manifest-path "$root/rusternetes/Cargo.toml"
cargo rustc --offline --locked --release -j "${JOBS:-4}" --bin oci-systemd-init --manifest-path "$root/systemd-runner-runtime/Cargo.toml" -- -C target-feature=+crt-static
headers=$(readelf -l "$root/target/release/oci-systemd-init")
if [[ $headers == *'Requesting program interpreter'* ]]; then
    echo 'The init executable requires a dynamic loader.' >&2
    exit 1
fi
install -m 755 "$root/target/release/rusternetes" "$root/target/release/oci-systemd-init" "$dest"
(cd "$dest" && sha256sum rusternetes oci-systemd-init)
