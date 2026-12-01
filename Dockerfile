# Build environments for the cxx-cmake family. ci has the toolchain and runs
# as root for GitHub Actions job containers. dev adds a dev user, sudo and
# zsh and is the stage people run. apt uses an Ubuntu snapshot
# (UBUNTU_SNAPSHOT); set it empty to use the live archive.
#
# Build: docker build --target dev -t cxx-cmake-container:dev-local .

# ubuntu:26.04 (resolute) by its multi-arch index digest (linux/amd64 and
# linux/arm64/v8), so both arches get the same manifest list. The digest is
# written out because Dependabot refreshes it and cannot read one behind an
# ARG. Bump the tag and the digest together.
FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db AS ci

# The FROM digest again, for versions.txt. RUN cannot read the FROM line, so
# this copy and test/expected-versions.env follow a bump by hand. ci.yml
# checks that they match.
ARG UBUNTU_DIGEST=sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db

# Apt snapshot (https://snapshot.ubuntu.com). The same ID gives the same
# package set months later. Empty uses the live archive: a fallback for when
# the snapshot service is down, never for CI.
ARG UBUNTU_SNAPSHOT=20261120T000000Z

# Set by BuildKit (amd64 / arm64); recorded in versions.txt.
ARG TARGETARCH

# ARG, not ENV, so the setting stays out of the published image.
ARG DEBIAN_FRONTEND=noninteractive

# The snapshot is HTTPS and the base image has no CA bundle, so ca-certificates
# comes from the live archive first. Then point apt at the snapshot, and put
# back to the snapshot's version whatever that first install brought in.
# snapshot.ubuntu.com drops out for minutes at a time (503s, once a 404), and a
# cold build spends about 25 minutes downloading from it, so one hiccup used to
# fail the whole image. apt retries each file with backoff, and apt-retry
# repeats a failed update or install a few times before giving up.
RUN <<'EOF'
set -eu
# Error-Mode any: by default apt-get update only warns when a source is
# unreachable and exits 0, so apt-retry would never retry an outage and the
# install after it would fail with "Unable to locate package".
cat > /etc/apt/apt.conf.d/80-retries <<'CONF'
Acquire::Retries "10";
Acquire::http::Timeout "60";
APT::Update::Error-Mode "any";
CONF
cat > /usr/local/sbin/apt-retry <<'SH'
#!/bin/sh
# apt-retry update | apt-retry install <packages...>
# Runs apt-get up to 6 times, waiting 30, 60, 90... seconds between tries.
set -u
: "${1:?usage: apt-retry update | apt-retry install <packages...>}"
n=1
while :; do
    if apt-get "$@"; then exit 0; fi
    if [ "$n" -ge 6 ]; then
        echo "apt-get $1 failed 6 times; if the errors above are download failures, the package archive (snapshot.ubuntu.com once configured) is unreachable (see README)" >&2
        exit 1
    fi
    sleep $((n * 30)); n=$((n + 1))
done
SH
chmod 0755 /usr/local/sbin/apt-retry
dpkg-query -W -f='${Package}=${Version}\n' | sort > /tmp/bootstrap-before
apt-retry update
apt-retry install -y --no-install-recommends ca-certificates
dpkg-query -W -f='${Package}=${Version}\n' | sort > /tmp/bootstrap-after

snapshot_field=""
if [ -n "${UBUNTU_SNAPSHOT}" ]; then
    snapshot_field="Snapshot: ${UBUNTU_SNAPSHOT}"
fi

# The stock file differs per arch: amd64 archive.ubuntu.com, arm64
# ports.ubuntu.com/ubuntu-ports. The snapshot service has no ports tree and on
# 26.04 arm64 is a first-class archive arch, so both use archive.ubuntu.com.
# Same layout as stock; both stanzas get the same Snapshot: field.
cat > /etc/apt/sources.list.d/ubuntu.sources <<SOURCES
# Managed by the cxx-cmake-container Dockerfile.
# archive.ubuntu.com on every architecture. When Snapshot: is present, package
# resolution and .deb downloads come from snapshot.ubuntu.com/ubuntu/<ID>;
# apt-get update still fetches index metadata from the live URIs: as well.

Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: resolute resolute-updates resolute-backports
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
${snapshot_field}

Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: resolute-security
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
${snapshot_field}
SOURCES

# Snapshot: (apt 3.2) sends the package cache, apt-cache policy and every .deb
# download to https://snapshot.ubuntu.com/ubuntu/<ID>/. apt-get update still
# fetches the index from the live URIs:, so the live archive has to be
# reachable then. Putting the snapshot in URIs: would remove that, and with
# it the one-line --build-arg UBUNTU_SNAPSHOT= fallback.
#
# Drop the live lists fetched for ca-certificates; from here on everything
# resolves against the snapshot.
rm -rf /var/lib/apt/lists/*

# The live archive moves on after the snapshot is taken, so ca-certificates can
# bring in newer versions than the snapshot has (it did: openssl and
# libssl3t64 from resolute-updates, after which the snapshot's libssl-dev no
# longer installed). Reinstall every package the bootstrap installed or
# upgraded at the snapshot's newest version, downgrading where the live one is
# newer, so the image never depends on the day it was built. Without a
# snapshot there is nothing to go back to.
if [ -n "${UBUNTU_SNAPSHOT}" ]; then
    apt-retry update
    pins=""
    for pkg in $(comm -13 /tmp/bootstrap-before /tmp/bootstrap-after | cut -d= -f1); do
        version=$(apt-cache madison "$pkg" | awk -F'|' 'NR == 1 { gsub(/ /, "", $2); print $2 }')
        if [ -z "$version" ]; then
            echo "bootstrap package $pkg is not in snapshot ${UBUNTU_SNAPSHOT}" >&2
            exit 1
        fi
        pins="$pins $pkg=$version"
    done
    if [ -n "$pins" ]; then
        echo "Putting the bootstrap packages back to the snapshot:$pins"
        # shellcheck disable=SC2086 # one word per package=version
        apt-retry install -y --no-install-recommends --allow-downgrades $pins
    fi
    rm -rf /var/lib/apt/lists/*
fi
rm -f /tmp/bootstrap-before /tmp/bootstrap-after
EOF

# The toolchain and what a CMake/CPM build and its CI steps need (git/curl
# for CPM, ccache for the CI cache, python3 for helper scripts). gcc/g++ are
# the release metapackages, gcc-15 (15.2.x) on resolute, and already ship the
# unversioned gcc/g++/cc/c++/gcov links, so no update-alternatives.
RUN <<'EOF'
set -eu
apt-retry update
apt-retry install -y --no-install-recommends \
    gcc \
    g++ \
    binutils \
    make \
    git \
    curl \
    pkg-config \
    ccache \
    python3 \
    xz-utils \
    file \
    ca-certificates
rm -rf /var/lib/apt/lists/*
EOF

# CMake 4.3.1 from Kitware's tarball: no Ubuntu archive has CMake >= 4.3
# (resolute has 4.2.3) and Wrynose 6.0.2 uses 4.3.1. Hashes are from
# cmake-4.3.1-SHA-256.txt on the release page; bump CMAKE_VERSION and both
# together. doc/ and man/ are skipped (~60 MB).
ARG CMAKE_VERSION=4.3.1

RUN <<'EOF'
set -eu
case "$(uname -m)" in
    x86_64)
        arch=x86_64
        sha256=208d76804009cbe8ec9aea0aa052c857c6e59bd289b43b9941c99324dc78b1d8
        ;;
    aarch64)
        arch=aarch64
        sha256=2c0eca48ac7d0e3a8b4120b801d48903b0630c8ff1e73c44a90398a300dec1ac
        ;;
    *)
        echo "unsupported architecture: $(uname -m)" >&2
        exit 1
        ;;
esac

tarball="cmake-${CMAKE_VERSION}-linux-${arch}.tar.gz"
url="https://github.com/Kitware/CMake/releases/download/v${CMAKE_VERSION}/${tarball}"

curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 --connect-timeout 30 -o "/tmp/${tarball}" "${url}"
echo "${sha256}  /tmp/${tarball}" | sha256sum -c -
tar --strip-components=1 -C /usr/local -xzf "/tmp/${tarball}" \
    --exclude="cmake-${CMAKE_VERSION}-linux-${arch}/doc" \
    --exclude="cmake-${CMAKE_VERSION}-linux-${arch}/man"
rm -f "/tmp/${tarball}"

test "$(cmake --version | head -n1)" = "cmake version ${CMAKE_VERSION}"
EOF

# Baseline dependencies and quality tools. Versioned LLVM packages only:
# unversioned clang/clang-tidy/clang-format on resolute are still LLVM 21.
# The clang symlinks go in /usr/local/bin; with one LLVM installed there is
# nothing for update-alternatives to choose between.
RUN <<'EOF'
set -eu
apt-retry update
apt-retry install -y --no-install-recommends \
    ninja-build \
    libssl-dev \
    libgtest-dev \
    libgmock-dev \
    libbenchmark-dev \
    python3-pytest \
    clang-22 \
    clang-tidy-22 \
    clang-format-22 \
    libclang-rt-22-dev \
    doxygen \
    graphviz \
    gcovr
rm -rf /var/lib/apt/lists/*

# We only want LLVM 22 in this image. We can't exclude LLVM 21 outright
# because Ubuntu's doxygen depends on three LLVM 21 libraries (libclang-cpp21,
# libclang1-21, libllvm21) to parse C++. So we allow those three and nothing
# else from LLVM 21.
#
# dpkg-query lists every installed package with the source package it was
# built from. All LLVM 21 packages come from the source package
# llvm-toolchain-21, whatever the binary is called, so we match on that
# instead of keeping a list of names. comm -23 drops the three we allow and
# leaves the rest. comm wants both inputs sorted the same way, which is what
# the temp file and LC_ALL=C are for. If anything is left, we fail the build
# and print it.
#
# The libraries are harmless. A clang-21 binary in /usr/bin would not be, so
# we check for that separately.
llvm21_allowed="$(mktemp)"
printf '%s\n' libclang-cpp21 libclang1-21 libllvm21 | LC_ALL=C sort > "${llvm21_allowed}"
llvm21_extra="$(dpkg-query -W -f '${source:Package} ${Package}\n' \
    | awk '$1 == "llvm-toolchain-21" { print $2 }' | LC_ALL=C sort \
    | LC_ALL=C comm -23 - "${llvm21_allowed}")"
rm -f "${llvm21_allowed}"
if [ -n "${llvm21_extra}" ]; then
    echo "unexpected LLVM 21 packages present; only LLVM 22 is allowed:" >&2
    echo "${llvm21_extra}" >&2
    exit 1
fi
if ls /usr/bin | grep -E -- '-21$'; then
    echo "LLVM 21 executables present in /usr/bin; only LLVM 22 is allowed" >&2
    exit 1
fi

for tool in clang clang++ clang-tidy clang-format run-clang-tidy; do
    ln -s "/usr/bin/${tool}-22" "/usr/local/bin/${tool}"
done
EOF

# doxygen-awesome-css v2.4.2, the Doxygen theme the library's docs build
# takes from the image. Fetched by commit (a tag can move) and each file is
# checked by SHA256; bumping the tag means recomputing every hash below.
ARG DOXYGEN_AWESOME_CSS_TAG=v2.4.2
ARG DOXYGEN_AWESOME_CSS_COMMIT=d52eafe3e9303399fda15661f3d7bb8fe3d7eabc

RUN <<'EOF'
set -eu
dest=/usr/share/doxygen-awesome-css
base="https://raw.githubusercontent.com/jothepro/doxygen-awesome-css/${DOXYGEN_AWESOME_CSS_COMMIT}"
mkdir -p "${dest}"

while read -r sha256 name; do
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 --connect-timeout 30 -o "${dest}/${name}" "${base}/${name}"
    echo "${sha256}  ${dest}/${name}" | sha256sum -c -
done <<'FILES'
5ec49e2dfd097f6b5384e3aae0476eab47748e311fc70e207925f8fcc37477b9 doxygen-awesome.css
dc7ddd235375b71ecb0af920faa6b925ee9445ac617f3bc962b0b0db97da7b4f doxygen-awesome-sidebar-only.css
c1939ca910d2282068482abc72e9edcf9835e4de153ebe8b428cbace92ed4c2c doxygen-awesome-sidebar-only-darkmode-toggle.css
de752867789ed21154983c22ef34441137b4cc558d5a2f92013f5b894483e5a4 doxygen-awesome-darkmode-toggle.js
009b4c9982c18bc68c6366321298316e9054a620e37b99de1276ff6a1e2c65a0 doxygen-awesome-fragment-copy-button.js
f9fe333b516cdc259a25475b0ca472e8e091fd7abf9020e54949c4677a7a427f doxygen-awesome-paragraph-link.js
a7d6a4d59809b650afd011af6fc8805075aeb5e310940fb9583a42652fe87ba8 doxygen-awesome-interactive-toc.js
805b4dd5371a0c602ae112deb698e84a5bed7af3d78ba76cde8022229a893542 doxygen-awesome-tabs.js
e3da754c3f657cc78594fa2e8a3283665f78c743df2485fa9e498a8973051191 LICENSE
FILES

chmod 0644 "${dest}"/*
EOF

# Tracy for the performance tier: the TracyClient static library, built with
# TRACY_ENABLE, with its Tracy::TracyClient CMake package, and the headless
# tracy-capture. The tarball is checked against its SHA-256. tracy-capture's
# own dependencies (capstone, zstd, PPQSort) come from Tracy's CMake by the
# git tags it names, unchecked: the one exception, see CONTRIBUTING.md.
# NO_ISA_EXTENSIONS keeps -march=native out of a binary built on CI.
ARG TRACY_VERSION=0.15.0

RUN <<'EOF'
set -eu
# CPM needs patch to apply Tracy's PPQSort patches.
apt-retry update
apt-retry install -y --no-install-recommends patch
rm -rf /var/lib/apt/lists/*

sha256=3d57da54aa67d7875da1e8fecd0bd5957675cef73c27dd52bffb6ab8d290a5e6
src="/tmp/tracy-${TRACY_VERSION}"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 --connect-timeout 30 \
    -o /tmp/tracy.tar.gz "https://github.com/wolfpld/tracy/archive/refs/tags/v${TRACY_VERSION}.tar.gz"
echo "${sha256}  /tmp/tracy.tar.gz" | sha256sum -c -
tar -C /tmp -xzf /tmp/tracy.tar.gz

cmake -S "${src}" -B /tmp/tracy-client -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr/local -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DTRACY_ENABLE=ON
cmake --build /tmp/tracy-client
cmake --install /tmp/tracy-client

cmake -S "${src}/capture" -B /tmp/tracy-capture -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DNO_ISA_EXTENSIONS=ON -DNO_CCACHE=ON
cmake --build /tmp/tracy-capture --target tracy-capture
install -m 0755 /tmp/tracy-capture/tracy-capture /usr/local/bin/tracy-capture

rm -rf /tmp/tracy.tar.gz "${src}" /tmp/tracy-client /tmp/tracy-capture
EOF

# spdlog 1.17.0, the app template's logger and Wrynose's version, built shared
# with its bundled fmt (12.1). Ubuntu's libspdlog-dev uses Ubuntu's fmt 10.1,
# whose compile-time format strings clang 22 rejects in C++23. The tarball is
# checked against its SHA-256; a bump changes SPDLOG_VERSION and the hash.
ARG SPDLOG_VERSION=1.17.0

RUN <<'EOF'
set -eu
sha256=d8862955c6d74e5846b3f580b1605d2428b11d97a410d86e2fb13e857cd3a744
src="/tmp/spdlog-${SPDLOG_VERSION}"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 --connect-timeout 30 \
    -o /tmp/spdlog.tar.gz "https://github.com/gabime/spdlog/archive/refs/tags/v${SPDLOG_VERSION}.tar.gz"
echo "${sha256}  /tmp/spdlog.tar.gz" | sha256sum -c -
tar -C /tmp -xzf /tmp/spdlog.tar.gz
cmake -S "${src}" -B /tmp/spdlog-build -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr/local -DSPDLOG_BUILD_SHARED=ON \
    -DSPDLOG_BUILD_EXAMPLE=OFF -DSPDLOG_INSTALL=ON
cmake --build /tmp/spdlog-build
cmake --install /tmp/spdlog-build
ldconfig
rm -rf /tmp/spdlog.tar.gz "${src}" /tmp/spdlog-build
EOF

# ruff, the Python linter for the app template's pytest tests. No Ubuntu
# release packages it, so the binary comes out of the PyPI wheel for this
# architecture, checked against its SHA-256. A bump changes RUFF_VERSION and
# both URLs and hashes, taken from https://pypi.org/project/ruff/#files.
ARG RUFF_VERSION=0.17.6

RUN <<'EOF'
set -eu
base=https://files.pythonhosted.org/packages
case "$(uname -m)" in
    x86_64)
        url="${base}/be/48/3df7d81249fd69ee6a49519b149fb5d11e13118fd7d0e8d65329a237087b/ruff-${RUFF_VERSION}-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl"
        sha256=aa3b08254a732acba246891089a152c47c5733dc36b8ecb76ce8602f8326e5e4
        ;;
    aarch64)
        url="${base}/eb/11/f3032684dcb3a676d7924545153d76fb56f76753e038f2ea650b99c71bdf/ruff-${RUFF_VERSION}-py3-none-manylinux_2_17_aarch64.manylinux2014_aarch64.whl"
        sha256=435241c61af5909a022f76219d3d1bf24730dc1bf0acabb5ddf4b569ab3cbb30
        ;;
    *)
        echo "unsupported architecture: $(uname -m)" >&2
        exit 1
        ;;
esac
curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 --connect-timeout 30 -o /tmp/ruff.whl "${url}"
echo "${sha256}  /tmp/ruff.whl" | sha256sum -c -
python3 -c 'import sys, zipfile; open(sys.argv[2], "wb").write(zipfile.ZipFile(sys.argv[1]).read(sys.argv[3]))' \
    /tmp/ruff.whl /usr/local/bin/ruff "ruff-${RUFF_VERSION}.data/scripts/ruff"
chmod 0755 /usr/local/bin/ruff
rm -f /tmp/ruff.whl
test "$(ruff --version)" = "ruff ${RUFF_VERSION}"
EOF

# util 0.3.0, the library template's last release that was its example, so the
# app template's example finds it with find_package and needs no checkout of
# the library. Built shared, its default, from the tag's tarball checked against
# its SHA-256. Newer examples are commits on the library's example branch.
ARG UTIL_VERSION=0.3.0

RUN <<'EOF'
set -eu
sha256=e8d0141614fb14a78f2b6976e60dcfc233a135c8fe64b36b80babac6b6478b6c
src="/tmp/cxx-cmake-library-${UTIL_VERSION}"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 --connect-timeout 30 \
    -o /tmp/util.tar.gz "https://github.com/SherlockInSpace/cxx-cmake-library/archive/refs/tags/v${UTIL_VERSION}.tar.gz"
echo "${sha256}  /tmp/util.tar.gz" | sha256sum -c -
tar -C /tmp -xzf /tmp/util.tar.gz
cmake -S "${src}" -B /tmp/util-build -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr/local -DBUILD_TESTING=OFF
cmake --build /tmp/util-build
cmake --install /tmp/util-build
ldconfig
rm -rf /tmp/util.tar.gz "${src}" /tmp/util-build
EOF

# The base image ships an `ubuntu` user and group at UID/GID 1000. dev puts
# the host user on 1000, where a leftover account would collide. Remove it so
# no UID >= 1000 exists in ci.
RUN <<'EOF'
set -eu
userdel -r ubuntu
if getent group ubuntu >/dev/null; then
    groupdel ubuntu
fi
EOF

# /etc/cxx-cmake-container/versions.txt: the image's inputs and the installed
# packages, so a published image can be traced back.
RUN <<'EOF'
set -eu
mkdir -p /etc/cxx-cmake-container
{
    echo "base-image: ubuntu:26.04@${UBUNTU_DIGEST}"
    echo "ubuntu-snapshot: ${UBUNTU_SNAPSHOT:-<live archive>}"
    echo "target-arch: ${TARGETARCH}"
    echo "gcc: $(gcc -dumpfullversion)"
    echo "clang: $(clang-22 -dumpversion)"
    echo "cmake: ${CMAKE_VERSION}"
    echo "ninja: $(ninja --version)"
    echo "doxygen-awesome-css: ${DOXYGEN_AWESOME_CSS_TAG}" \
        "(${DOXYGEN_AWESOME_CSS_COMMIT})"
    echo "tracy: ${TRACY_VERSION}"
    echo "spdlog: ${SPDLOG_VERSION}"
    echo "ruff: ${RUFF_VERSION}"
    echo "util: ${UTIL_VERSION}"
    echo
    echo "# installed packages (dpkg-query -W)"
    dpkg-query -W -f '${binary:Package}=${Version}\n' | sort
} > /etc/cxx-cmake-container/versions.txt
EOF

# dev: ci plus a user account, sudo and zsh. ci stays root because GitHub
# Actions job containers need it; dev is the only stage a person runs. UID
# and GID are the build-time ids. docker/entrypoint.sh moves dev to
# HOST_UID/HOST_GID at start when they are set, so the published image fits
# any host without a rebuild.
FROM ci AS dev

ARG DEBIAN_FRONTEND=noninteractive
ARG UID=1000
ARG GID=1000

# ubuntu.sources came from ci, so this resolves against the same snapshot.
RUN <<'EOF'
set -eu
apt-retry update
apt-retry install -y --no-install-recommends \
    sudo \
    zsh
rm -rf /var/lib/apt/lists/*
EOF

# ci removed the stock ubuntu account, so 1000 is free. The entrypoint runs
# as dev and needs the sudo rule to remap its own account. A new volume
# mounted on the ccache directory copies its owner from the image, so it is
# created here for dev.
RUN <<'EOF'
set -eu
groupadd --gid "${GID}" dev
useradd --uid "${UID}" --gid dev --create-home --shell /usr/bin/zsh dev
echo 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/dev
chmod 0440 /etc/sudoers.d/dev
install -d -o dev -g dev /work /home/dev/.cache /home/dev/.cache/ccache
EOF

COPY --chown=dev:dev docker/zshrc /home/dev/.zshrc
COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh

USER dev
WORKDIR /work
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["zsh"]

# yocto: ci plus the SDK from meta-cxx-cmake, for cross-compiling to the
# layer's qemuarm64 target. Source $YOCTO_SDK_ENV and run CMake as usual:
# the SDK exports CMAKE_TOOLCHAIN_FILE. amd64 gets the SDK built for x86_64
# hosts, arm64 the one for aarch64 hosts. What it builds runs only on aarch64
# hardware.
FROM ci AS yocto

# The installers are assets of the meta-cxx-cmake release and the hashes come
# from its SHA256SUMS. A bump changes META_CXX_CMAKE_VERSION and both hashes.
ARG META_CXX_CMAKE_VERSION=0.2.0
ARG YOCTO_VERSION=6.0.2

RUN <<'EOF'
set -eu
case "$(uname -m)" in
    x86_64)
        host=x86_64
        sha256=5ca92f13ec5bffb6a51060da68e45b9650dca59a404de8f4353ce7a8c1499328
        ;;
    aarch64)
        host=aarch64
        sha256=0f17f3755c56a535eb49c4c0fa25b0de258f5399583d57bb6f995d1d5bd6b663
        ;;
    *)
        echo "unsupported architecture: $(uname -m)" >&2
        exit 1
        ;;
esac

installer="poky-glibc-${host}-core-image-minimal-cortexa57-qemuarm64-toolchain-${YOCTO_VERSION}.sh"
url="https://github.com/SherlockInSpace/meta-cxx-cmake/releases/download/v${META_CXX_CMAKE_VERSION}/${installer}"

curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 --connect-timeout 30 -o "/tmp/${installer}" "${url}"
echo "${sha256}  /tmp/${installer}" | sha256sum -c -
sh "/tmp/${installer}" -y -d "/opt/poky/${YOCTO_VERSION}"
rm -f "/tmp/${installer}"

{
    echo
    echo "meta-cxx-cmake: ${META_CXX_CMAKE_VERSION}"
    echo "yocto-sdk: ${YOCTO_VERSION} (${host} host, qemuarm64 target)"
} >> /etc/cxx-cmake-container/versions.txt
EOF

ENV YOCTO_SDK_ENV=/opt/poky/${YOCTO_VERSION}/environment-setup-cortexa57-poky-linux
