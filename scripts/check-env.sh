#!/usr/bin/env bash
# Verifies this machine matches the team's pinned stack (scripts/versions.env + rust-toolchain.toml).
# Read-only: changes nothing. Paste the output into the onboarding issue.
#
# Usage: bash scripts/check-env.sh        (from the repo, in a desktop terminal)
# Exit code: 0 = all pinned items match, 1 = at least one FAIL.

# shellcheck source-path=SCRIPTDIR
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=versions.env
source "$SCRIPT_DIR/versions.env"
AVC_WS="${AVC_WS:-$(cd "$SCRIPT_DIR/.." && pwd)}"
PX4_DIR="${PX4_DIR:-$HOME/PX4-Autopilot}"
PX4_WS="${PX4_WS:-$HOME/px4_ws}"

FAILS=0
row() { printf '%-5s %-22s %s\n' "$1" "$2" "$3"; }
pass() { row "PASS" "$1" "$2"; }
fail() {
  row "FAIL" "$1" "$2"
  FAILS=$((FAILS + 1))
}
info() { row "info" "$1" "$2"; }
check() { # name have want
  if [[ "$2" == "$3" ]]; then pass "$1" "$2"; else fail "$1" "have '$2', want '$3'"; fi
}
git_ref() { # dir -> exact tag, else branch, else "missing"
  [[ -d "$1/.git" ]] || {
    echo "missing"
    return
  }
  git -C "$1" describe --tags --exact-match 2>/dev/null || git -C "$1" rev-parse --abbrev-ref HEAD 2>/dev/null
}
gz_major() { # gz binary [env -u ... prefix handled by caller] -> major version or "missing"
  local v
  v="$("$@" sim --versions 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | sort -V | tail -1)"
  echo "${v:-missing}"
}

echo "AVC 2027 environment check - $(date '+%Y-%m-%d %H:%M') - $(whoami)@$(hostname) ($(uname -m))"
echo "--------------------------------------------------------------------------"

# OS
# shellcheck disable=SC1091
. /etc/os-release
check "Ubuntu" "${VERSION_CODENAME:-unknown}" "$UBUNTU_CODENAME_PIN"

# ROS
if [[ -f "/opt/ros/$ROS_DISTRO_PIN/setup.bash" ]]; then
  set +u
  # shellcheck disable=SC1090
  source "/opt/ros/$ROS_DISTRO_PIN/setup.bash"
  # shellcheck disable=SC1091
  [[ -f "$PX4_WS/install/setup.bash" ]] && source "$PX4_WS/install/setup.bash"
  set -u
  check "ROS 2 distro" "${ROS_DISTRO:-none}" "$ROS_DISTRO_PIN"
else
  fail "ROS 2 distro" "/opt/ros/$ROS_DISTRO_PIN not installed"
fi
for d in /opt/ros/*; do
  if [[ -d "$d" && "$(basename "$d")" != "$ROS_DISTRO_PIN" ]]; then
    fail "Extra ROS install" "$d (remove it, or make sure it's never sourced)"
  fi
done

# Gazebo: ROS vendor copy (what ros_gz and 'gz' on PATH use) and PX4's system copy
v="$(gz_major gz)"
if [[ "${v%%.*}" == "$GZ_MAJOR_PIN" ]]; then
  pass "Gazebo (ROS vendor)" "gz-sim $v (Harmonic)"
else fail "Gazebo (ROS vendor)" "have '$v', want gz-sim $GZ_MAJOR_PIN.x"; fi
if [[ -x /usr/bin/gz ]]; then
  v="$(gz_major env -u LD_LIBRARY_PATH -u GZ_CONFIG_PATH /usr/bin/gz)"
  if [[ "${v%%.*}" == "$GZ_MAJOR_PIN" ]]; then
    pass "Gazebo (PX4 system)" "gz-sim $v (Harmonic)"
  else fail "Gazebo (PX4 system)" "have '$v', want gz-sim $GZ_MAJOR_PIN.x"; fi
else
  fail "Gazebo (PX4 system)" "/usr/bin/gz missing (run setup-sim-ubuntu.sh)"
fi

# PX4 stack
check "PX4" "$(git_ref "$PX4_DIR")" "$PX4_VERSION"
check "px4_msgs" "$(git_ref "$PX4_WS/src/px4_msgs")" "$PX4_MSGS_BRANCH"
check "XRCE-DDS Agent" "$(git_ref "$PX4_WS/src/Micro-XRCE-DDS-Agent")" "$XRCE_AGENT_VERSION"
if command -v MicroXRCEAgent >/dev/null 2>&1; then
  pass "MicroXRCEAgent" "on PATH"
else fail "MicroXRCEAgent" "not on PATH (build ~/px4_ws)"; fi

# Rust
# shellcheck disable=SC1091
[[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
want_rust="$(sed -nE 's/^channel *= *"([^"]+)".*/\1/p' "$AVC_WS/rust-toolchain.toml" 2>/dev/null)"
have_rust="$(cd "$AVC_WS" && rustc --version 2>/dev/null | awk '{print $2}')"
check "rustc (in repo)" "${have_rust:-missing}" "${want_rust:-missing rust-toolchain.toml}"
if (cd "$AVC_WS" && rustup target list --installed 2>/dev/null | grep -q '^thumbv8m.main-none-eabihf$'); then
  pass "Pico 2 Rust target" "thumbv8m.main-none-eabihf"
else
  fail "Pico 2 Rust target" "missing (rustup installs it from rust-toolchain.toml on first cargo run)"
fi
v="$(cargo install --list 2>/dev/null | sed -nE 's/^cargo-ament-build v([0-9.]+):/\1/p')"
check "cargo-ament-build" "${v:-missing}" "$CARGO_AMENT_BUILD_VERSION"
for pkg in colcon-cargo colcon-ros-cargo; do
  v="$(python3 -c "import importlib.metadata as m; print(m.version('$pkg'))" 2>/dev/null)"
  want="$COLCON_CARGO_VERSION"
  [[ "$pkg" == colcon-ros-cargo ]] && want="$COLCON_ROS_CARGO_VERSION"
  check "$pkg" "${v:-missing}" "$want"
done

# Optional / informational
if command -v probe-rs >/dev/null 2>&1; then
  v="$(probe-rs --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
  check "probe-rs (firmware)" "${v:-unknown}" "$PROBE_RS_VERSION"
else
  info "probe-rs (firmware)" "not installed (only needed for Pico work: setup --firmware)"
fi
info "Repo commit" "$(git -C "$AVC_WS" log -1 --format='%h %s' 2>/dev/null || echo unknown)"
if glxinfo -B 2>/dev/null | grep -qi llvmpipe; then
  info "OpenGL" "software rendering (llvmpipe): use HEADLESS=1 + CPU viewer"
else
  info "OpenGL" "$(glxinfo -B 2>/dev/null | sed -nE 's/^OpenGL renderer string: //p' | head -1)"
fi

echo "--------------------------------------------------------------------------"
if [[ "$FAILS" -eq 0 ]]; then
  echo "ALL PINNED VERSIONS MATCH"
  exit 0
else
  echo "$FAILS check(s) FAILED. Fix them (usually: re-run scripts/setup-sim-ubuntu.sh) and run this again."
  exit 1
fi
