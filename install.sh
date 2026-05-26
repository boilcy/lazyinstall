#!/usr/bin/env bash
set -Eeuo pipefail

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

ISAAC_SIM_ZIP="${ISAAC_SIM_ZIP:-$HOME/Downloads/isaac-sim-standalone-5.1.0-linux-x86_64.zip}"
ISAAC_SIM_URL="${ISAAC_SIM_URL:-https://downloads.isaacsim.nvidia.com/isaac-sim-standalone-5.1.0-linux-x86_64.zip}"
ISAACSIM_PATH="${ISAACSIM_PATH:-$HOME/isaacsim}"
ISAACLAB_DIR="${ISAACLAB_DIR:-$HOME/IsaacLab}"
ISAACLAB_REPO="${ISAACLAB_REPO:-https://github.com/isaac-sim/IsaacLab.git}"
GITHUB_PROXY="${GITHUB_PROXY:-}"
NVIDIA_DRIVER_PACKAGE="${NVIDIA_DRIVER_PACKAGE:-nvidia-driver-595}"
NVIDIA_DKMS_PACKAGE="${NVIDIA_DKMS_PACKAGE:-nvidia-dkms-${NVIDIA_DRIVER_PACKAGE##*-}}"
RT_KERNEL_VERSION="${RT_KERNEL_VERSION:-6.18.13}"
RT_PATCH_VERSION="${RT_PATCH_VERSION:-rt4}"
RT_BUILD_DIR="${RT_BUILD_DIR:-$HOME/rt-kernel-build}"

# -----------------------------------------------------------------------------
# Terminal output
# -----------------------------------------------------------------------------

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
NC=$'\033[0m'

log() {
  printf '%s\n' "${BLUE}==>${NC} $*"
}

ok() {
  printf '%s\n' "${GREEN}OK:${NC} $*"
}

warn() {
  printf '%s\n' "${YELLOW}WARN:${NC} $*" >&2
}

die() {
  printf '%s\n' "${RED}ERROR:${NC} $*" >&2
  exit 1
}

# -----------------------------------------------------------------------------
# Common helpers
# -----------------------------------------------------------------------------

confirm() {
  local prompt="${1:-Continue?}"
  local answer
  read -r -p "$prompt [y/N] " answer
  [[ "$answer" == "y" || "$answer" == "Y" || "$answer" == "yes" || "$answer" == "YES" ]]
}

normalize_proxy_prefix() {
  local proxy="$1"

  [[ -n "$proxy" ]] || return 0

  if [[ "$proxy" != */ ]]; then
    proxy="${proxy}/"
  fi

  printf '%s' "$proxy"
}

github_url() {
  local url="$1"
  local proxy

  proxy="$(normalize_proxy_prefix "$GITHUB_PROXY")"

  if [[ -n "$proxy" && ( "$url" == https://github.com/* || "$url" == https://raw.githubusercontent.com/* ) ]]; then
    printf '%s%s' "$proxy" "$url"
  else
    printf '%s' "$url"
  fi
}

git_with_optional_github_proxy() {
  local proxy

  proxy="$(normalize_proxy_prefix "$GITHUB_PROXY")"

  if [[ -n "$proxy" ]]; then
    git -c "url.${proxy}https://github.com/.insteadOf=https://github.com/" "$@"
  else
    git "$@"
  fi
}

pause() {
  read -r -p "Press Enter to continue..."
}

ensure_sudo() {
  if [[ "$(id -u)" -eq 0 ]]; then
    die "Do not run this script as root. Run it as a normal user with sudo permission."
  fi

  sudo -v
}

apt_install() {
  ensure_sudo
  sudo apt-get update
  sudo apt-get install -y "$@"
}

check_ubuntu() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    if [[ "${ID:-}" != "ubuntu" ]]; then
      warn "This script is written for Ubuntu. Detected: ${PRETTY_NAME:-unknown}"
    else
      log "Detected ${PRETTY_NAME:-Ubuntu}."
    fi
  fi
}

# -----------------------------------------------------------------------------
# Isaac Sim install
# -----------------------------------------------------------------------------

validate_isaacsim_archive() {
  local archive="$1"

  [[ -s "$archive" ]] || return 1
  unzip -tq "$archive" >/dev/null
}

download_isaacsim_archive() {
  local partial_zip="${ISAAC_SIM_ZIP}.part"

  if [[ -f "$ISAAC_SIM_ZIP" ]]; then
    if ! validate_isaacsim_archive "$ISAAC_SIM_ZIP"; then
      warn "Existing Isaac Sim archive is incomplete or corrupted: $ISAAC_SIM_ZIP"
      confirm "Delete it and download again?" || die "Invalid Isaac Sim archive: $ISAAC_SIM_ZIP"
      rm -f "$ISAAC_SIM_ZIP"
    else
      ok "Using existing Isaac Sim archive: $ISAAC_SIM_ZIP"
      return 0
    fi
  fi

  warn "Isaac Sim archive was not found locally."
  printf 'Download URL: %s\n' "$ISAAC_SIM_URL"
  warn "By downloading and using Isaac Sim, the user must comply with NVIDIA Isaac Sim license terms."
  confirm "Download Isaac Sim automatically now?" || die "Isaac Sim archive is required: $ISAAC_SIM_ZIP"

  mkdir -p "$(dirname "$ISAAC_SIM_ZIP")"

  if command -v curl >/dev/null 2>&1; then
    curl -fL --continue-at - "$ISAAC_SIM_URL" -o "$partial_zip"
  elif command -v wget >/dev/null 2>&1; then
    wget -c "$ISAAC_SIM_URL" -O "$partial_zip"
  else
    apt_install curl
    curl -fL --continue-at - "$ISAAC_SIM_URL" -o "$partial_zip"
  fi

  if ! validate_isaacsim_archive "$partial_zip"; then
    warn "Downloaded Isaac Sim archive did not pass zip validation: $partial_zip"
    warn "Keeping partial file for resume; rerun the script to continue downloading."
    die "Isaac Sim download is incomplete or corrupted."
  fi

  mv -f "$partial_zip" "$ISAAC_SIM_ZIP"
  ok "Isaac Sim archive downloaded: $ISAAC_SIM_ZIP"
}

install_isaacsim() {
  log "Installing Isaac Sim from $ISAAC_SIM_ZIP"

  apt_install unzip curl
  download_isaacsim_archive

  if [[ -d "$ISAACSIM_PATH" ]] && [[ -n "$(find "$ISAACSIM_PATH" -mindepth 1 -maxdepth 1 2>/dev/null)" ]]; then
    warn "Isaac Sim directory already exists and is not empty: $ISAACSIM_PATH"
    confirm "Overwrite by extracting into this directory anyway?" || return 0
  fi

  mkdir -p "$ISAACSIM_PATH"
  unzip -o "$ISAAC_SIM_ZIP" -d "$ISAACSIM_PATH"

  if [[ -x "$ISAACSIM_PATH/post_install.sh" ]]; then
    log "Running Isaac Sim post_install.sh"
    (cd "$ISAACSIM_PATH" && ./post_install.sh)
  else
    warn "post_install.sh was not found or is not executable under $ISAACSIM_PATH"
  fi

  if [[ -x "$ISAACSIM_PATH/python.sh" ]]; then
    "$ISAACSIM_PATH/python.sh" -c "print('Isaac Sim configuration is now complete.')"
  fi

  ok "Isaac Sim installation step finished."
}

# -----------------------------------------------------------------------------
# IsaacLab install
# -----------------------------------------------------------------------------

install_isaaclab() {
  local clone_url

  log "Installing IsaacLab"
  [[ -x "$ISAACSIM_PATH/python.sh" ]] || die "Isaac Sim python.sh not found. Install Isaac Sim first or set ISAACSIM_PATH."

  apt_install git cmake build-essential
  clone_url="$(github_url "$ISAACLAB_REPO")"

  if [[ -d "$ISAACLAB_DIR/.git" ]]; then
    log "IsaacLab repository already exists. Pulling latest changes."
    git_with_optional_github_proxy -C "$ISAACLAB_DIR" pull --ff-only
  elif [[ -e "$ISAACLAB_DIR" ]]; then
    die "ISAACLAB_DIR exists but is not a git repository: $ISAACLAB_DIR"
  else
    git_with_optional_github_proxy clone "$clone_url" "$ISAACLAB_DIR"
  fi

  ln -sfn "$ISAACSIM_PATH" "$ISAACLAB_DIR/_isaac_sim"

  log "Checking Isaac Sim Python."
  "$ISAACSIM_PATH/python.sh" -c "print('Isaac Sim configuration is now complete.')"

  log "Running IsaacLab installer."
  (cd "$ISAACLAB_DIR" && ./isaaclab.sh --install)

  if confirm "Run IsaacLab smoke test now? This may open a simulation window."; then
    (cd "$ISAACLAB_DIR" && ./isaaclab.sh -p scripts/tutorials/00_sim/create_empty.py)
  fi

  ok "IsaacLab installation step finished."
}

# -----------------------------------------------------------------------------
# GitHub proxy
# -----------------------------------------------------------------------------

configure_github_proxy() {
  local input

  printf '\nCurrent GitHub proxy: %s\n' "${GITHUB_PROXY:-disabled}"
  printf 'Examples:\n'
  printf '  https://gh-proxy.com/\n'
  printf '  https://gh.llkk.cc/\n'
  printf '\nLeave empty to disable GitHub proxy for this run.\n'
  read -r -p "GitHub proxy URL: " input

  GITHUB_PROXY="$input"
  if [[ -n "$GITHUB_PROXY" ]]; then
    GITHUB_PROXY="$(normalize_proxy_prefix "$GITHUB_PROXY")"
  fi

  ok "GitHub proxy is now: ${GITHUB_PROXY:-disabled}"
}

# -----------------------------------------------------------------------------
# NVIDIA driver reinstall
# -----------------------------------------------------------------------------

reinstall_nvidia_driver() {
  warn "This will purge NVIDIA/CUDA packages and remove NVIDIA/CUDA apt source files."
  confirm "Continue with NVIDIA driver reinstall?" || return 0

  ensure_sudo
  sudo apt-get purge -y 'nvidia-*' 'libnvidia-*' 'cuda-*' 'nvidia-cuda-*'
  sudo apt-get autoremove -y
  sudo apt-get autoclean
  sudo rm -f /etc/apt/sources.list.d/*nvidia* /etc/apt/sources.list.d/*cuda*

  if command -v updatedb >/dev/null 2>&1; then
    sudo updatedb || warn "updatedb failed; continuing."
  fi
  sudo ldconfig

  sudo apt-get update
  sudo env IGNORE_PREEMPT_RT_PRESENCE=1 apt-get install -y \
    dkms \
    "linux-headers-$(uname -r)" \
    "$NVIDIA_DRIVER_PACKAGE" \
    "$NVIDIA_DKMS_PACKAGE"

  ok "NVIDIA driver reinstall step finished. Reboot is recommended."
}

# -----------------------------------------------------------------------------
# Realtime kernel install
# -----------------------------------------------------------------------------

kernel_major_minor() {
  local version="$1"
  awk -F. '{print $1 "." $2}' <<<"$version"
}

download_with_fallback() {
  local output_name="$1"
  shift

  local url
  for url in "$@"; do
    if curl -fL "$url" -o "$output_name"; then
      return 0
    fi
    warn "Download failed: $url"
  done

  return 1
}

install_rt_permissions() {
  ensure_sudo

  if ! getent group realtime >/dev/null; then
    sudo addgroup realtime
  fi

  sudo usermod -a -G realtime "$USER"

  local limits_file="/etc/security/limits.d/99-realtime.conf"
  sudo tee "$limits_file" >/dev/null <<'EOF'
@realtime soft rtprio 99
@realtime soft priority 99
@realtime soft memlock 102400
@realtime hard rtprio 99
@realtime hard priority 99
@realtime hard memlock 102400
EOF

  ok "Realtime permissions configured in $limits_file. Log out and back in for group changes to apply."
}

install_rt_kernel() {
  local major="${RT_KERNEL_VERSION%%.*}"
  local major_minor
  local source_tar="linux-${RT_KERNEL_VERSION}.tar.xz"
  local source_sign="linux-${RT_KERNEL_VERSION}.tar.sign"
  local patch_xz="patch-${RT_KERNEL_VERSION}-${RT_PATCH_VERSION}.patch.xz"
  local patch_sign="patch-${RT_KERNEL_VERSION}-${RT_PATCH_VERSION}.patch.sign"
  local source_url
  local patch_url
  local patch_url_older
  local gpg_cmd="gpg"

  major_minor="$(kernel_major_minor "$RT_KERNEL_VERSION")"
  source_url="https://www.kernel.org/pub/linux/kernel/v${major}.x/${source_tar}"
  patch_url="https://www.kernel.org/pub/linux/kernel/projects/rt/${major_minor}/${patch_xz}"
  patch_url_older="https://www.kernel.org/pub/linux/kernel/projects/rt/${major_minor}/older/${patch_xz}"

  warn "Compiling a realtime kernel can take a long time and several GB of disk space."
  warn "Ubuntu 22.04/24.04 users may prefer Ubuntu Pro realtime kernel when available."
  printf 'Source URL: %s\nPatch URL:  %s\n' "$source_url" "$patch_url"
  confirm "Build and install RT kernel ${RT_KERNEL_VERSION}-${RT_PATCH_VERSION}?" || return 0

  apt_install build-essential bc curl debhelper dpkg-dev devscripts fakeroot libssl-dev libelf-dev bison flex cpio kmod rsync libncurses-dev xz-utils patch gnupg

  mkdir -p "$RT_BUILD_DIR"
  pushd "$RT_BUILD_DIR" >/dev/null

  log "Downloading Linux kernel source and RT patch."
  download_with_fallback "$source_tar" "$source_url"
  download_with_fallback "$source_sign" "${source_url%.xz}.sign" || warn "Kernel signature download failed; continuing without signature."
  download_with_fallback "$patch_xz" "$patch_url" "$patch_url_older"
  download_with_fallback "$patch_sign" "${patch_url%.xz}.sign" "${patch_url_older%.xz}.sign" || warn "Patch signature download failed; continuing without signature."

  if [[ -f "$source_sign" && -f "$patch_sign" ]] && confirm "Verify downloaded signatures with gpg?"; then
    if command -v gpg2 >/dev/null 2>&1; then
      gpg_cmd="gpg2"
    fi
    "$gpg_cmd" --verify "$source_sign" || warn "Kernel source signature verification failed. You may need to import kernel.org signing keys."
    "$gpg_cmd" --verify "$patch_sign" || warn "RT patch signature verification failed. You may need to import kernel.org signing keys."
  fi

  log "Extracting source and patch."
  rm -rf "linux-${RT_KERNEL_VERSION}" "patch-${RT_KERNEL_VERSION}-${RT_PATCH_VERSION}.patch"
  xz -dkf "$source_tar"
  xz -dkf "$patch_xz"
  tar xf "linux-${RT_KERNEL_VERSION}.tar"

  cd "linux-${RT_KERNEL_VERSION}"
  patch -p1 < "../patch-${RT_KERNEL_VERSION}-${RT_PATCH_VERSION}.patch"

  log "Preparing kernel config from current kernel."
  cp -v "/boot/config-$(uname -r)" .config
  scripts/config --disable DEBUG_INFO || true
  scripts/config --disable DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT || true
  scripts/config --disable DEBUG_KERNEL || true
  scripts/config --disable SYSTEM_TRUSTED_KEYS || true
  scripts/config --disable SYSTEM_REVOCATION_LIST || true
  scripts/config --disable PREEMPT_NONE || true
  scripts/config --disable PREEMPT_VOLUNTARY || true
  scripts/config --disable PREEMPT || true
  scripts/config --enable PREEMPT_RT || true
  make olddefconfig

  log "Building Debian kernel packages with $(nproc) jobs."
  make -j"$(nproc)" bindeb-pkg

  log "Installing generated kernel packages."
  sudo env IGNORE_PREEMPT_RT_PRESENCE=1 dpkg -i ../linux-headers-*.deb ../linux-image-*.deb

  install_rt_permissions

  ok "RT kernel installed. Reboot and select the new kernel in GRUB."
  printf 'After reboot, verify with:\n  uname -a\n  cat /sys/kernel/realtime\n'
  popd >/dev/null
}

# -----------------------------------------------------------------------------
# Verification
# -----------------------------------------------------------------------------

verify_status() {
  print_header
  check_ubuntu
  printf '\n'

  if [[ -x "$ISAACSIM_PATH/python.sh" ]]; then
    ok "Isaac Sim python found: $ISAACSIM_PATH/python.sh"
  else
    warn "Isaac Sim python not found: $ISAACSIM_PATH/python.sh"
  fi

  if [[ -d "$ISAACLAB_DIR/.git" ]]; then
    ok "IsaacLab repository found: $ISAACLAB_DIR"
  else
    warn "IsaacLab repository not found: $ISAACLAB_DIR"
  fi

  if command -v nvidia-smi >/dev/null 2>&1; then
    nvidia-smi --query-gpu=driver_version,name --format=csv,noheader || true
  else
    warn "nvidia-smi not found."
  fi

  if [[ -r /sys/kernel/realtime ]]; then
    printf 'RT kernel flag: '
    cat /sys/kernel/realtime
  else
    warn "/sys/kernel/realtime not found. Current kernel may not be PREEMPT_RT."
  fi
}

# -----------------------------------------------------------------------------
# Main menu
# -----------------------------------------------------------------------------

print_header() {
  clear
  cat <<EOF
${BLUE}AILab Isaac / NVIDIA / RT Kernel Installer${NC}

Current settings:
  Isaac Sim zip:        $ISAAC_SIM_ZIP
  Isaac Sim URL:        $ISAAC_SIM_URL
  Isaac Sim path:       $ISAACSIM_PATH
  IsaacLab path:        $ISAACLAB_DIR
  IsaacLab repo:        $ISAACLAB_REPO
  GitHub proxy:         ${GITHUB_PROXY:-disabled}
  NVIDIA driver:        $NVIDIA_DRIVER_PACKAGE
  NVIDIA DKMS package:  $NVIDIA_DKMS_PACKAGE
  RT kernel version:    ${RT_KERNEL_VERSION}-${RT_PATCH_VERSION}
  RT build directory:   $RT_BUILD_DIR

EOF
}

install_all() {
  install_rt_kernel
  reinstall_nvidia_driver
  install_isaacsim
  install_isaaclab
}

main_menu() {
  while true; do
    print_header
    cat <<'EOF'
Menu:
  1) Install Isaac Sim
  2) Install IsaacLab
  3) Reinstall NVIDIA driver
  4) Install realtime kernel
  5) Configure realtime permissions only
  6) Configure GitHub proxy
  7) Run all main steps
  8) Verify status
  0) Exit

EOF

    local choice
    read -r -p "Select an option: " choice

    case "$choice" in
      1) install_isaacsim; pause ;;
      2) install_isaaclab; pause ;;
      3) reinstall_nvidia_driver; pause ;;
      4) install_rt_kernel; pause ;;
      5) install_rt_permissions; pause ;;
      6) configure_github_proxy; pause ;;
      7) install_all; pause ;;
      8) verify_status; pause ;;
      0) exit 0 ;;
      *) warn "Invalid option: $choice"; pause ;;
    esac
  done
}

main_menu "$@"
