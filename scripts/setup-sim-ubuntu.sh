#!/usr/bin/env bash
# AVC 2027 dev + simulation environment for Ubuntu 24.04 (arm64 VM or x86_64 desktop).
#
# Pinned stack (everyone must match; scripts/check-env.sh verifies it):
#   Ubuntu 24.04 "noble"   ROS 2 Jazzy's only Tier 1 Ubuntu (amd64 + arm64)
#   ROS 2 Jazzy            LTS, supported until May 2029
#   Gazebo Harmonic        the Gazebo release paired with Jazzy (gz-sim 8)
#   PX4 v1.18.0 + px4_msgs release/1.18 + Micro XRCE-DDS Agent v2.4.3
#   Rust: version from rust-toolchain.toml, plus colcon-cargo / colcon-ros-cargo for rclrs
#
# NOT Lyrical (ROS 2 May 2026 LTS): it targets Ubuntu 26.04; on 24.04 it's Tier 3 only.
# NOT Kilted: non-LTS, end of life December 2026.
#
# Pins:    scripts/versions.env + rust-toolchain.toml (change them in a PR, never locally)
# Builds:  ~/px4_ws (px4_msgs + agent) and this repo's workspace
# Usage:   bash scripts/setup-sim-ubuntu.sh              (everyone)
#          bash scripts/setup-sim-ubuntu.sh --firmware   (also Pico 2 flashing/debug tools)
# Safe to re-run: each step skips work that's already done.

# shellcheck source-path=SCRIPTDIR
set -euo pipefail

# Pinned versions live in scripts/versions.env (one source of truth for setup + check).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "$SCRIPT_DIR/versions.env" ]]; then
  echo "scripts/versions.env not found. Run this from a clone of avc-2027: bash scripts/setup-sim-ubuntu.sh" >&2
  exit 1
fi
# shellcheck source=versions.env
source "$SCRIPT_DIR/versions.env"

AVC_WS="${AVC_WS:-$(cd "$SCRIPT_DIR/.." && pwd)}" # the repo this script lives in
PX4_DIR="${PX4_DIR:-$HOME/PX4-Autopilot}"
PX4_WS="${PX4_WS:-$HOME/px4_ws}"

WITH_FIRMWARE=0
for arg in "$@"; do
  case "$arg" in
  --firmware) WITH_FIRMWARE=1 ;;
  -h | --help)
    sed -n '2,19p' "$0"
    exit 0
    ;;
  *)
    echo "Unknown option: $arg" >&2
    exit 1
    ;;
  esac
done

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[warn] %s\033[0m\n' "$*"; }
die() {
  printf '\033[1;31m[error] %s\033[0m\n' "$*" >&2
  exit 1
}

# Checks an existing git checkout is at the pinned tag/branch; stops if not.
require_ref() { # dir expected_ref
  local dir="$1" want="$2" have
  have="$(git -C "$dir" describe --tags --exact-match 2>/dev/null ||
    git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
  if [[ "$have" != "$want" ]]; then
    die "$dir is at '$have' but the team pin is '$want'.
       Fix: git -C $dir fetch --tags && git -C $dir checkout $want && git -C $dir submodule update --init --recursive
       (or move it aside and re-run this script)."
  fi
  echo "$dir at $want"
}

# --------------------------------------------------------------------------
# 0. Preflight
# --------------------------------------------------------------------------
[[ $EUID -ne 0 ]] || die "Run as your normal user, not root. The script calls sudo when it needs to."
# shellcheck disable=SC1091
. /etc/os-release
[[ "${VERSION_CODENAME:-}" == "$UBUNTU_CODENAME_PIN" ]] || die "Needs Ubuntu 24.04 ($UBUNTU_CODENAME_PIN); found ${PRETTY_NAME:-unknown}."
step "Preflight: $(uname -m), ${PRETTY_NAME}"

if [[ -n "${ROS_DISTRO:-}" && "${ROS_DISTRO}" != "$ROS_DISTRO_PIN" ]]; then
  die "This shell has ROS '$ROS_DISTRO' sourced. Remove that from ~/.bashrc, open a new terminal, re-run."
fi
if [[ -d /opt/ros ]]; then
  for d in /opt/ros/*; do
    if [[ -d "$d" && "$(basename "$d")" != "$ROS_DISTRO_PIN" ]]; then
      warn "Found another ROS install: $d. The team uses only /opt/ros/$ROS_DISTRO_PIN; never source $d."
    fi
  done
fi

sudo apt-get update
sudo apt-get install -y curl git software-properties-common locales mesa-utils

if glxinfo -B 2>/dev/null | grep -qi llvmpipe; then
  warn "OpenGL is software-rendered (llvmpipe). Gazebo will be slow; in a VM use HEADLESS=1 + 'LIBGL_ALWAYS_SOFTWARE=1 gz sim -g'."
fi

if [[ -f /etc/apt/sources.list.d/ubuntu.sources ]] &&
  ! grep -q 'noble-updates' /etc/apt/sources.list.d/ubuntu.sources; then
  warn "noble-updates isn't in your apt sources; ros-dev-tools may fail to install."
  warn "Fix: set 'Suites: noble noble-updates noble-backports' in /etc/apt/sources.list.d/ubuntu.sources"
fi

# --------------------------------------------------------------------------
# 1. Locale (ROS needs UTF-8)
# --------------------------------------------------------------------------
step "Locale"
sudo locale-gen en_US en_US.UTF-8
sudo update-locale LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8
export LANG=en_US.UTF-8

# --------------------------------------------------------------------------
# 2. ROS 2 apt repository
# --------------------------------------------------------------------------
step "ROS 2 apt repository"
sudo add-apt-repository -y universe
if ! dpkg -s ros2-apt-source >/dev/null 2>&1; then
  ROS_APT_SOURCE_VERSION=$(curl -fsSL https://api.github.com/repos/ros-infrastructure/ros-apt-source/releases/latest |
    grep -F '"tag_name"' | awk -F'"' '{print $4}')
  [[ -n "$ROS_APT_SOURCE_VERSION" ]] || die "Couldn't look up the ros-apt-source version (GitHub API)."
  curl -fL -o /tmp/ros2-apt-source.deb \
    "https://github.com/ros-infrastructure/ros-apt-source/releases/download/${ROS_APT_SOURCE_VERSION}/ros2-apt-source_${ROS_APT_SOURCE_VERSION}.${UBUNTU_CODENAME:-${VERSION_CODENAME}}_all.deb"
  sudo dpkg -i /tmp/ros2-apt-source.deb
else
  echo "ros2-apt-source already installed"
fi

# --------------------------------------------------------------------------
# 3. ROS 2 Jazzy + ros_gz (brings Gazebo Harmonic via Jazzy's gz_*_vendor packages)
#    The ROS apt repo only keeps the latest Jazzy sync, so exact patch versions
#    can't be frozen; distro + Gazebo major are what we pin and check.
# --------------------------------------------------------------------------
step "ROS 2 ${ROS_DISTRO_PIN} desktop, dev tools, ros_gz"
sudo apt-get update
sudo apt-get install -y "ros-${ROS_DISTRO_PIN}-desktop" ros-dev-tools "ros-${ROS_DISTRO_PIN}-ros-gz" \
  python3-pip libclang-dev
[[ -f /etc/ros/rosdep/sources.list.d/20-default.list ]] || sudo rosdep init
rosdep update --rosdistro "$ROS_DISTRO_PIN"

# --------------------------------------------------------------------------
# 4. Rust toolchain (version from rust-toolchain.toml) + ROS 2 Rust build tools
# --------------------------------------------------------------------------
step "Rust"
[[ -f "$AVC_WS/rust-toolchain.toml" ]] || die "$AVC_WS/rust-toolchain.toml missing; pull the latest main."
RUST_VERSION="$(sed -nE 's/^channel *= *"([^"]+)".*/\1/p' "$AVC_WS/rust-toolchain.toml")"
[[ -n "$RUST_VERSION" ]] || die "Couldn't read the Rust version from rust-toolchain.toml."
echo "Using Rust $RUST_VERSION from rust-toolchain.toml"
if ! command -v rustup >/dev/null 2>&1 && [[ ! -x "$HOME/.cargo/bin/rustup" ]]; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain none
fi
# shellcheck disable=SC1091
source "$HOME/.cargo/env"
rustup toolchain install "$RUST_VERSION" --profile minimal \
  --component rustfmt --component clippy --target thumbv8m.main-none-eabihf
rustup default "$RUST_VERSION"

# cargo-ament-build + colcon plugins let colcon build rclrs (Rust) ROS packages.
if ! cargo ament-build --help >/dev/null 2>&1; then
  cargo install --locked --version "$CARGO_AMENT_BUILD_VERSION" cargo-ament-build
fi
# colcon is the apt (system) Python's, so its plugins go in the user site-packages.
python3 -m pip install --user --break-system-packages --quiet \
  "colcon-cargo==${COLCON_CARGO_VERSION}" "colcon-ros-cargo==${COLCON_ROS_CARGO_VERSION}"

if [[ "$WITH_FIRMWARE" == 1 ]]; then
  step "Firmware tools (Pico 2): probe-rs ${PROBE_RS_VERSION}"
  sudo apt-get install -y libudev-dev pkg-config
  if ! probe-rs --version 2>/dev/null | grep -q "$PROBE_RS_VERSION"; then
    cargo install --locked --version "$PROBE_RS_VERSION" probe-rs-tools
  fi
  echo "Debug-probe USB access needs probe-rs's udev rules: https://probe.rs/docs/getting-started/probe-setup/"
fi

# --------------------------------------------------------------------------
# 5. PX4 SITL (+ Gazebo Harmonic via PX4's own setup script)
#    This installs a second Harmonic copy (gz-harmonic from packages.osrfoundation.org)
#    that PX4 builds against. Same major (gz-sim 8) as the ROS vendor copy, and
#    Gazebo keeps ABI stable within a major, so the two interoperate. check-env.sh
#    verifies both are gz-sim 8.
# --------------------------------------------------------------------------
step "PX4 ${PX4_VERSION}"
if [[ ! -d "$PX4_DIR/.git" ]]; then
  git clone --recursive --branch "$PX4_VERSION" https://github.com/PX4/PX4-Autopilot.git "$PX4_DIR"
fi
require_ref "$PX4_DIR" "$PX4_VERSION"

# --no-nuttx skips the flight-controller cross-compiler; we only need SITL here.
bash "$PX4_DIR/Tools/setup/ubuntu.sh" --no-nuttx

# Build SITL with ROS paths stripped, so PX4's CMake picks up the system Gazebo
# rather than anything from /opt/ros if this shell already sources ROS.
(cd "$PX4_DIR" && env -u AMENT_PREFIX_PATH -u CMAKE_PREFIX_PATH -u ROS_DISTRO make px4_sitl)

# --------------------------------------------------------------------------
# 6. px4_msgs + Micro XRCE-DDS Agent workspace
# --------------------------------------------------------------------------
step "px4_msgs (${PX4_MSGS_BRANCH}) + XRCE-DDS Agent (${XRCE_AGENT_VERSION}) -> $PX4_WS"
mkdir -p "$PX4_WS/src"
[[ -d "$PX4_WS/src/px4_msgs" ]] ||
  git clone --branch "$PX4_MSGS_BRANCH" https://github.com/PX4/px4_msgs.git "$PX4_WS/src/px4_msgs"
[[ -d "$PX4_WS/src/Micro-XRCE-DDS-Agent" ]] ||
  git clone --branch "$XRCE_AGENT_VERSION" https://github.com/eProsima/Micro-XRCE-DDS-Agent.git \
    "$PX4_WS/src/Micro-XRCE-DDS-Agent"
require_ref "$PX4_WS/src/px4_msgs" "$PX4_MSGS_BRANCH"
require_ref "$PX4_WS/src/Micro-XRCE-DDS-Agent" "$XRCE_AGENT_VERSION"
(
  set +u # ROS setup scripts reference unset variables
  # shellcheck disable=SC1091
  # shellcheck disable=SC1090
  source "/opt/ros/${ROS_DISTRO_PIN}/setup.bash"
  cd "$PX4_WS"
  colcon build --symlink-install
)

# --------------------------------------------------------------------------
# 7. avc-2027 workspace (if cloned)
# --------------------------------------------------------------------------
if [[ -d "$AVC_WS/src" ]]; then
  step "Building $AVC_WS"
  (
    set +u
    # shellcheck disable=SC1091
    # shellcheck disable=SC1090
    source "/opt/ros/${ROS_DISTRO_PIN}/setup.bash"
    # shellcheck disable=SC1091
    source "$PX4_WS/install/setup.bash"
    cd "$AVC_WS"
    rosdep install --from-paths src --ignore-src -y --rosdistro "$ROS_DISTRO_PIN"
    colcon build --symlink-install
  )
else
  warn "No repo at $AVC_WS. Clone avc-2027 there (or set AVC_WS) and re-run to build it."
fi

# --------------------------------------------------------------------------
# 8. Shell setup
# --------------------------------------------------------------------------
step "Shell setup (~/.bashrc)"
MARK_BEGIN="# >>> avc-2027 sim env >>>"
if ! grep -qF "$MARK_BEGIN" ~/.bashrc; then
  cat >>~/.bashrc <<EOF

$MARK_BEGIN
source "\$HOME/.cargo/env"
source /opt/ros/${ROS_DISTRO_PIN}/setup.bash
[ -f "$PX4_WS/install/setup.bash" ] && source "$PX4_WS/install/setup.bash"
[ -f "$AVC_WS/install/setup.bash" ] && source "$AVC_WS/install/setup.bash"
export PX4_DIR="$PX4_DIR"
# <<< avc-2027 sim env <<<
EOF
  echo "Added Rust/ROS/PX4/AVC sourcing to ~/.bashrc"
else
  echo "Shell setup already in ~/.bashrc"
fi

step "Done. Open a NEW terminal, then:"
cat <<'EOF'
  0. Version check:        bash scripts/check-env.sh   (from the repo; paste the output in the onboarding issue)
  1. Drone in Gazebo:      cd $PX4_DIR && make px4_sitl gz_x500
  2. XRCE agent (new tab): MicroXRCEAgent udp4 -p 8888
  3. PX4 topics in ROS:    ros2 topic list | grep /fmu/
  4. AVC handoff:          ros2 launch avc_mission_sim mission.launch.py
EOF
