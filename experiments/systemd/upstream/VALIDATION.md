# OCI layer whiteouts in systemd

The local patch enables OCI whiteouts in `systemd-pull oci`. A marker hides lower-layer paths while preserving files, directories and hardlinks created in the current layer, regardless of TAR entry order. An opaque directory stays opaque when a later explicit marker hides one of its children. [OCI changeset rules](https://github.com/opencontainers/image-spec/blob/v1.1.1/layer.md#whiteouts)

The patch includes source context from systemd at the revision below, licensed under the [GNU Lesser General Public License v2.1 or later](LICENSE.LGPL2.1).

New extractions use the `.oci-v2-` cache prefix. Existing mount stacks keep pointing to their original layers. Re-import an affected image to construct a corrected stack.

## Reproduce on a disposable Linux VM

Tests ran on Ubuntu 26.10 amd64, kernel 7.3.0-11-generic, with the Ubuntu systemd build dependencies, Git, Meson, Python 3 and an ext4 scratch directory. The mounted-stack test needs root, overlayfs and kernel 6.13 or later. Use an absolute path to this directory as `evidence`.

```sh
git clone https://github.com/systemd/systemd.git
cd systemd
git checkout --detach a28ccc33c51c9e2bc1d76eb4cf3053aeb0864252
meson setup -Dman=disabled -Dhtml=disabled -Dtranslations=false -Dtests=true -Doptimization=1 -Ddebug=false build
meson compile -C build -j 4 systemd-pull systemd-mstack systemd-import
sudo bash "$evidence/check-whiteouts.sh" build
```

The baseline exits with status 1. The simpler two-layer fixture also showed literal markers and deleted files in the merged view on both upstream and Ubuntu's 261.3-0ubuntu3. Enabling the converter alone failed on the late directory marker with `File exists`. Apply the complete patch and repeat from the same checkout. [Recorded results](evidence.txt)

```sh
git apply --check "$evidence/oci-whiteouts.patch"
git apply "$evidence/oci-whiteouts.patch"
meson test -C build -v test-oci-util
meson compile -C build -j 4 systemd-pull systemd-mstack systemd-import
sudo bash "$evidence/check-whiteouts.sh" build
```

The patched binaries passed all 40 mounted checks across a fresh and a seeded legacy cache in each of two runs. The test checks entries and their contents in both marker orders, implicit and explicit directory recreation, inode identity for a hardlink and the interaction between opaque and explicit markers. Ordinary TAR import preserved the literal marker filenames. The OCI unit test passed. [Recorded results](evidence.txt)

The patch extends the existing rootless integration test, `test/units/TEST-13-NSPAWN.pull-oci.sh`. An earlier two-layer run with basic whiteouts, `systemd-nspawn` and an ordinary `RootMStack=` unit passed up to its `PrivatePIDs=yes` check. The distribution's 261.3 service executor received a mountfsd permission error at that step. Upstream has changed the executor's lifetime during namespace setup. The ordered fixture was verified with mounted stacks using the rebuilt command-line tools. [Related upstream fix](https://github.com/systemd/systemd/commit/bacc400aacf257d157f686c00e33edb6e6fd55d3)

The patch includes systemd's mandatory README marker. The human contributor reviews the changes and removes the marker before submitting. [Upstream repository instructions](https://github.com/systemd/systemd/blob/a28ccc33c51c9e2bc1d76eb4cf3053aeb0864252/AGENTS.md) · [Contribution policy](https://github.com/systemd/systemd/blob/a28ccc33c51c9e2bc1d76eb4cf3053aeb0864252/docs/CONTRIBUTING.md#policy-on-the-use-of-large-language-models-llms-and-ai-tooling)
