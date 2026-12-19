#!/usr/bin/env bash
# =============================================================================
# ubuntu-vm.sh - Build an Ubuntu, Lubuntu or Kubuntu 26.04 desktop VM on Proxmox VE 9
#   (formerly lubuntu-vm.sh, in solchjg/lubuntu-proxmox-vm-install)
# =============================================================================
#
# Run as root on the Proxmox host:   bash ubuntu-vm.sh
#
# Fully unattended: no installer to click through and no console typing.
#
# What it does, in order:
#   1. Restarts itself inside a tmux session (if not already in one), so it
#      keeps running when you close the Proxmox shell. Reattach with
#      'tmux attach -t ubuntu-vm'.
#   2. Pre-flight checks (root, Proxmox VE 9, required tools).
#   3. Downloads the official Ubuntu 26.04 server cloud image (or reuses the
#      cached copy when its SHA256 still matches the newest release).
#   4. Asks for VM settings with plain terminal prompts ("default" or "advanced",
#      modelled on community-scripts' ubuntu-vm.sh), the 'sadmin' password,
#      SSH options, an optional root password and remote desktop options.
#   5. Creates the VM from the cloud image. cloud-init creates 'sadmin' and
#      installs qemu-guest-agent + openssh-server on first boot.
#   6. Through the guest agent (qm guest exec) it installs ubuntu-desktop,
#      lubuntu-desktop or kubuntu-desktop (the package set the ISO installs),
#      nala, runs nala upgrade, configures OpenSSH (optional key, optional
#      PermitRootLogin yes, root password) and sets up remote desktop (RDP):
#      the newest c-nergy xrdp installer on Lubuntu and Kubuntu, GNOME Remote
#      Desktop on Ubuntu (its GNOME has no X11 session for xrdp).
#   7. Disables cloud-init, removes its config, reboots once to check the
#      desktop login comes up, shuts down and takes the snapshot
#      'initial-install'.
#
# Rerun the script and choose "Modify an existing VM" to change RAM, cores,
# MAC, display or disk size, rerun setup steps, or roll back / take snapshots.
# At the end it can upload the log and screenshots to a private GitHub repo.
#
# Assumptions / limits:
#   * The VM needs internet access through the chosen bridge (DHCP).
#   * cloud-init reads its config from a "snippets" storage; if none exists
#     the script offers to enable snippets on the 'local' storage. The
#     snippet holds only a SHA-512 hash of the sadmin password, is mode 0600
#     and is deleted once the VM is set up.
#   * Everything that runs inside the guest is logged to
#     /var/log/ubuntu-vm-setup.log in the guest.
#   * Everything shown on screen is also logged on the host to
#     /var/log/ubuntu-vm/ubuntu-vm-<date>.log (root-only, 0600). Passwords
#     are never printed, so they never reach the log.
# =============================================================================

set -Eeuo pipefail

# -----------------------------------------------------------------------------
# Constants
# -----------------------------------------------------------------------------
UBUNTU_SERIES="26.04"
UBUNTU_CODENAME="resolute"
CLOUD_IMAGE_BASE="https://cloud-images.ubuntu.com/releases/server/${UBUNTU_CODENAME}/release"
CLOUD_IMAGE_NAME="ubuntu-${UBUNTU_SERIES}-server-cloudimg-amd64.img"
IMAGE_CACHE_DIR="/var/lib/vz/template/cache"   # where the cloud image is cached
TMUX_SESSION="ubuntu-vm"
SCRIPT_URL="https://raw.githubusercontent.com/solchjg/ubuntu-proxmox-vm-install/main/ubuntu-vm.sh"
XRDP_PRODUCTS_URL="https://www.c-nergy.be/products.html"
XRDP_FALLBACK_URL="https://c-nergy.be/downloads/xRDP/xrdp-installer-1.6.zip"
VM_USER="sadmin"
SNAPSHOT_NAME="initial-install"
GUEST_LOG="/var/log/ubuntu-vm-setup.log" # log file inside the guest
LOG_DIR="/var/log/ubuntu-vm"              # host log directory (root only)
LOG_FILE="${LOG_DIR}/ubuntu-vm-$(date +%Y%m%d-%H%M%S).log"
TEMP_DIR="$(mktemp -d)"

# Colours for status messages
YW=$'\033[33m'; GN=$'\033[1;92m'; RD=$'\033[01;31m'; BL=$'\033[36m'; CL=$'\033[m'
BOLD=$'\033[1m'

# Values filled in by the menus (defaults match the requested spec)
VMID=""
MACHINE_TYPE="q35"
DISK_SIZE="40"            # GiB; Claude Code (deployer) wants about 40
DISK_CACHE="none"
STORAGE="local-lvm"
HN="lubuntu"
FLAVOR="lubuntu"          # desktop flavor: ubuntu (GNOME), lubuntu (LXQt) or kubuntu (KDE Plasma); see set_flavor
DESKTOP_PKG="lubuntu-desktop"
DESKTOP_EXTRA=""          # extra packages for the flavor (Kubuntu: its X11 session, for xrdp)
DESKTOP_NAME="Lubuntu"
XDG_DESKTOP="LXQt"        # XDG_CURRENT_DESKTOP passed to the xrdp installer
RDP_KIND="xrdp"           # remote desktop: xrdp (c-nergy) or grd (GNOME Remote Desktop)
OLD_LOG_DIR="/var/log/lubuntu-vm"          # names used before the rename to ubuntu-vm
OLD_GH_CONF_DIR="/root/.config/lubuntu-vm"
BIOS="ovmf"
CPU_TYPE="host"           # host: Cowork in Claude Desktop needs nested virtualization
CORE_COUNT="2"
RAM_SIZE="8192"           # MiB
BRG="vmbr0"
MAC="02:$(openssl rand -hex 5 | tr '[:lower:]' '[:upper:]' | sed 's/\(..\)/\1:/g; s/:$//')"
VLAN=""
MTU=""
KEYBOARD=""
DISPLAY_TYPE="virtio"     # VirtIO-GPU (std VGA showed no console in testing)
VERBOSE="no"
START_VM="yes"
VM_CREATED="no"           # set once qm create succeeds; lets abort clean up
SNIPPET_STORAGE=""        # storage holding the cloud-init user-data snippet
SNIPPET_PATH=""

# Post-install choices
VM_PASSWORD=""
SSH_PUBKEY=""
PERMIT_ROOT="no"
ROOT_PW=""                # optional root password; must differ from VM_PASSWORD
XRDP_FLAGS=""             # c-nergy switches: -s sound redirection, -l custom login screen
FIREFOX_DEB="no"          # replace the Firefox snap with Mozilla's .deb
REMOVE_SNAP="no"          # remove every snap and snapd, and block snapd from coming back
INSTALL_BRAVE="no"        # Brave + Brave Origin
INSTALL_KEEPASSXC="no"    # KeePassXC password manager (Ubuntu archive)
INSTALL_RUSTCONN="no"     # RustConn connection manager (its openSUSE Build Service APT repository)
RUN_DEPLOYER="no"         # run the Claude Code deployer in the VM at the end (over SSH)
DEPLOYER_REPO="https://github.com/solchjg/claude-code-install-scripts.git"
DEPLOYER_SCRIPT="Claude_Code_Lubuntu_Deployer.sh"
SSH_KEY_SOURCE=""         # what was typed for the SSH key (a file path or the key); saved as a default
SETTINGS_MODE="default"   # default or advanced; saved as a default
DEFAULTS_LOADED=""        # path of the saved defaults in use, if any
SHOTS=()                  # screenshots taken in this run (for upload)
GH_CONF_DIR="/root/.config/ubuntu-vm"    # upload settings (repo + token), root only

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
# set_flavor ubuntu|lubuntu|kubuntu: the desktop installed on top of the
# Ubuntu cloud image. Every VM gets the tag 'ubuntu-vm' (this script's marker)
# and its flavor's name as a tag, which is how Modify finds the flavor again.
# VMs from before the rename have only 'lubuntu' (plus 'kubuntu' for Kubuntu).
set_flavor() {
  RDP_KIND="xrdp"
  case "$1" in
    # Ubuntu 26.04's GNOME is Wayland-only (there is no GNOME on Xorg session
    # any more), so xrdp can't serve it; GNOME Remote Desktop does RDP itself.
    ubuntu)  FLAVOR="ubuntu"; DESKTOP_PKG="ubuntu-desktop"; DESKTOP_EXTRA=""
             DESKTOP_NAME="Ubuntu"; XDG_DESKTOP="GNOME"; RDP_KIND="grd" ;;
    # Kubuntu 26.04 logs in to Wayland only; xrdp needs an X11 session, which
    # plasma-session-x11 still provides (not installed by default).
    kubuntu) FLAVOR="kubuntu"; DESKTOP_PKG="kubuntu-desktop"; DESKTOP_EXTRA="plasma-session-x11"
             DESKTOP_NAME="Kubuntu"; XDG_DESKTOP="KDE" ;;
    *)       FLAVOR="lubuntu"; DESKTOP_PKG="lubuntu-desktop"; DESKTOP_EXTRA=""
             DESKTOP_NAME="Lubuntu"; XDG_DESKTOP="LXQt" ;;
  esac
}

# The tags of VM $1, one per line.
vm_tags() {
  sed -n 's/^tags: //p' "/etc/pve/qemu-server/${1}.conf" 2>/dev/null | head -n1 | sed 's/[;, ]/\n/g'
}
# True if this script created VM $1 (tag 'ubuntu-vm', or 'lubuntu' from before the rename).
is_our_vm() { vm_tags "$1" | grep -qxE 'ubuntu-vm|lubuntu'; }
# Flavor of VM $1 from its tags: kubuntu, ubuntu or (default) lubuntu.
vm_flavor() {
  local t; t="$(vm_tags "$1")"
  if grep -qx kubuntu <<<"$t"; then echo kubuntu
  elif grep -qx ubuntu <<<"$t"; then echo ubuntu
  else echo lubuntu; fi
}
# List this script's VMs (and the header line of qm list).
list_our_vms() {
  qm list | awk 'NR==1 || $1 ~ /^[0-9]+$/' | while read -r id rest; do
    if [[ "$id" == VMID ]] || is_our_vm "$id"; then echo "   $id $rest"; fi
  done
}

# Move settings and logs from the names used before the rename (lubuntu-vm).
migrate_old_names() {
  if [[ -d "$OLD_GH_CONF_DIR" && ! -e "$GH_CONF_DIR" ]]; then
    mkdir -p "$(dirname "$GH_CONF_DIR")" && mv "$OLD_GH_CONF_DIR" "$GH_CONF_DIR"
  fi
  if [[ -d "$OLD_LOG_DIR" && ! -e "$LOG_DIR" ]]; then
    mv "$OLD_LOG_DIR" "$LOG_DIR"
  fi
  return 0
}

msg_info()  { echo -e " ${YW}…${CL} $*"; }
msg_ok()    { echo -e " ${GN}✓${CL} $*"; }
msg_warn()  { echo -e " ${YW}!${CL} ${YW}$*${CL}"; }
msg_error() { echo -e " ${RD}✗ $*${CL}" >&2; }

cleanup() { rm -rf "$TEMP_DIR"; }

# Copy everything printed to stdout/stderr into LOG_FILE, with colour codes
# stripped. The directory and file are readable by root only. Prompts are
# logged, but what you type is not (the terminal echoes it, not the script),
# passwords are read with echo off, and the script never prints a password.
start_logging() {
  umask 077
  mkdir -p "$LOG_DIR"
  chmod 700 "$LOG_DIR"
  : >"$LOG_FILE"
  chmod 600 "$LOG_FILE"
  exec > >(tee >(sed -u -e 's/\x1b\[[0-9;?]*[A-Za-z]//g' -e 's/\x1b[()][A-Z0-9]//g' >>"$LOG_FILE")) 2>&1
  echo "=== ubuntu-vm.sh started $(date '+%F %T') on $(hostname) ==="
  umask 022   # back to normal for the image and anything else the script writes
}
trap cleanup EXIT
trap 'msg_error "Failed at line $LINENO: $BASH_COMMAND"' ERR
trap 'trap - INT; abort_install "Interrupted (Ctrl+C)."' INT

exit_script() {
  echo -e "\n ${YW}User exited script${CL}\n"
  exit 0
}

# Run a command, hiding its output unless VERBOSE=yes.
run() {
  if [[ "$VERBOSE" == "yes" ]]; then "$@"; else "$@" >/dev/null 2>&1; fi
}

header_info() {
  clear
  cat <<'EOF'
    __    __  __               __
   / /   / / / /_  __  _______/ /___  __
  / /   / / / / / / / / / __ \/ __/ / / /
 / /___/ /_/ / /_/ / /_/ / / / /_/ /_/ /
/_____/\____/_.___/\__,_/_/ /_/\__/\__,_/  26.04 VM for Proxmox VE 9

EOF
}

# -----------------------------------------------------------------------------
# 0. Keep running when the shell closes
# -----------------------------------------------------------------------------
# Closing the Proxmox web shell kills whatever runs in it. Unless we are
# already inside tmux, start a tmux session that runs this script and attach
# to it. If the shell closes, the session keeps going:
#   tmux attach -t ubuntu-vm
ensure_tmux() {
  local ans cmd
  [[ -n "${TMUX:-}" || "${UBUNTU_VM_NO_TMUX:-${LUBUNTU_VM_NO_TMUX:-0}}" == "1" ]] && return 0
  if tmux has-session -t "$TMUX_SESSION" 2>/dev/null; then
    echo " A '${TMUX_SESSION}' session is already running; attaching to it."
    exec tmux attach -t "$TMUX_SESSION"
  fi
  if ! command -v tmux >/dev/null 2>&1; then
    echo " tmux keeps this script running if the Proxmox shell is closed."
    read -r -p " Install tmux now (apt-get install tmux)? [Y/n]: " ans
    if [[ "${ans,,}" == n* ]]; then
      echo " Continuing without tmux: keep this shell open until the script ends."
      return 0
    fi
    apt-get install -y tmux >/dev/null || { echo " Could not install tmux; continuing without it."; return 0; }
  fi
  # Run from this file if we have one, otherwise fetch the script again
  # (it was started with: bash -c "$(curl ...)").
  if [[ -f "${BASH_SOURCE[0]:-}" ]]; then
    cmd="bash $(printf '%q' "$(readlink -f "${BASH_SOURCE[0]}")")"
  else
    cmd="bash -c \"\$(curl -fsSL ${SCRIPT_URL})\""
  fi
  tmux new-session -d -s "$TMUX_SESSION" \
    "${cmd}; echo; read -r -p ' Script finished. Press Enter to close this tmux session. ' _"
  echo
  echo " The script now runs inside the tmux session '${TMUX_SESSION}'."
  echo " If this shell closes or you leave the page, it keeps running."
  echo " To get back to it later, open a shell on this host and run:"
  echo
  echo "     tmux attach -t ${TMUX_SESSION}"
  echo
  read -r -t 30 -p " Press Enter to continue (continues by itself in 30 seconds)... " _ || true
  exec tmux attach -t "$TMUX_SESSION"
}

# -----------------------------------------------------------------------------
# 1. Pre-flight checks
# -----------------------------------------------------------------------------
preflight() {
  if [[ "$(id -u)" -ne 0 ]]; then
    msg_error "Run this script as root on the Proxmox host."
    exit 1
  fi
  if ! command -v pveversion >/dev/null 2>&1; then
    msg_error "pveversion not found; this does not look like a Proxmox VE host."
    exit 1
  fi
  local pve_major
  pve_major="$(pveversion | sed -n 's#^pve-manager/\([0-9]\+\).*#\1#p')"
  if [[ "$pve_major" != "9" ]]; then
    msg_warn "This script targets Proxmox VE 9 (found: $(pveversion))."
    ask_yn "This script was written for Proxmox VE 9. Continue anyway?" n || exit_script
  fi
  local tool
  for tool in curl sha256sum perl qm pvesm pvesh openssl; do
    command -v "$tool" >/dev/null 2>&1 || { msg_error "Missing required tool: $tool"; exit 1; }
  done
}

# -----------------------------------------------------------------------------
# 2. Cloud image
# -----------------------------------------------------------------------------
# Download the newest Ubuntu 26.04 cloud image into the cache, or reuse the
# cached copy if it still matches the published SHA256. Sets IMAGE_PATH.
ensure_image() {
  local sha
  msg_info "Checking the newest Ubuntu ${UBUNTU_SERIES} cloud image"
  sha="$(curl -fsSL "${CLOUD_IMAGE_BASE}/SHA256SUMS" | awk -v f="*${CLOUD_IMAGE_NAME}" '$2==f {print $1}')"
  if [[ -z "$sha" ]]; then
    msg_error "No checksum published for ${CLOUD_IMAGE_NAME} at ${CLOUD_IMAGE_BASE}"
    exit 1
  fi
  mkdir -p "$IMAGE_CACHE_DIR"
  IMAGE_PATH="${IMAGE_CACHE_DIR}/${CLOUD_IMAGE_NAME}"
  if [[ -f "$IMAGE_PATH" ]] && echo "${sha}  ${IMAGE_PATH}" | sha256sum -c --status; then
    msg_ok "Cached cloud image is the newest release: ${IMAGE_PATH}"
    return 0
  fi
  [[ -f "$IMAGE_PATH" ]] && msg_info "Cached image is outdated; downloading the new release"
  msg_info "Downloading ${CLOUD_IMAGE_BASE}/${CLOUD_IMAGE_NAME}"
  curl -fL --progress-bar -o "${IMAGE_PATH}.part" "${CLOUD_IMAGE_BASE}/${CLOUD_IMAGE_NAME}" 2>/dev/tty
  if ! echo "${sha}  ${IMAGE_PATH}.part" | sha256sum -c --status; then
    rm -f "${IMAGE_PATH}.part"
    msg_error "Checksum mismatch for ${CLOUD_IMAGE_NAME}; download removed."
    exit 1
  fi
  mv -f "${IMAGE_PATH}.part" "$IMAGE_PATH"   # replaces the older image
  msg_ok "Downloaded and verified ${CLOUD_IMAGE_NAME}"
}

# Find a storage that can hold cloud-init snippets. If there is none, offer
# to add 'snippets' to the content types of the 'local' storage.
ensure_snippet_storage() {
  local ans content
  SNIPPET_STORAGE="$(pvesm status -content snippets 2>/dev/null | awk 'NR>1 && $3=="active" {print $1; exit}')"
  if [[ -z "$SNIPPET_STORAGE" ]]; then
    echo
    echo " cloud-init needs a storage with the 'snippets' content type, and none has it."
    read -r -p " Enable snippets on the 'local' storage? [Y/n]: " ans
    if [[ "${ans,,}" == n* ]]; then
      msg_error "Cannot continue without snippets storage."
      exit 1
    fi
    content="$(pvesh get /storage/local --output-format json | perl -MJSON -0777 -ne 'print decode_json($_)->{content}')"
    pvesm set local --content "${content},snippets"
    # Remember that we did this, so Uninstall can offer to undo it.
    ( umask 077; mkdir -p "$GH_CONF_DIR"; touch "${GH_CONF_DIR}/snippets-enabled-on-local" )
    SNIPPET_STORAGE="local"
    msg_ok "Enabled snippets on 'local'"
  fi
}

# -----------------------------------------------------------------------------
# 3. Settings menus
# -----------------------------------------------------------------------------
get_valid_nextid() {
  local id
  id="$(pvesh get /cluster/nextid)"
  while [[ -e "/etc/pve/qemu-server/${id}.conf" || -e "/etc/pve/lxc/${id}.conf" ]]; do
    id=$((id + 1))
  done
  echo "$id"
}

# Plain terminal prompts. Each shows the default in brackets; Enter keeps it.
#   ask VAR "Question" "default"
ask() {
  local _answer
  read -r -p " $2 [$3]: " _answer
  printf -v "$1" '%s' "${_answer:-$3}"
}

#   ask_yn "Question" y|n    -> returns 0 for yes
ask_yn() {
  local a hint
  [[ "$2" == y ]] && hint="Y/n" || hint="y/N"
  while true; do
    read -r -p " $1 [$hint]: " a
    case "${a:-$2}" in
      [yY]|[yY][eE][sS]) return 0 ;;
      [nN]|[nN][oO]) return 1 ;;
    esac
    echo " Please answer y or n."
  done
}

#   choose VAR "Question" default_number value1 "label1" value2 "label2" ...
choose() {
  local var="$1" question="$2" def="$3" n i=1 a
  shift 3
  local values=() labels=()
  while (($#)); do values+=("$1"); labels+=("$2"); shift 2; done
  n=${#values[@]}
  echo " $question"
  for ((i = 1; i <= n; i++)); do
    printf '   %d) %s%s\n' "$i" "${labels[i-1]}" "$([[ $i -eq $def ]] && echo '  (default)')"
  done
  while true; do
    read -r -p " Choice [${def}]: " a
    a="${a:-$def}"
    if [[ "$a" =~ ^[0-9]+$ ]] && ((a >= 1 && a <= n)); then
      printf -v "$var" '%s' "${values[a-1]}"
      return 0
    fi
    echo " Please enter a number from 1 to ${n}."
  done
}

#   choose_value VAR "Question" current_value value1 "label1" ...
# Like choose, with the default given as a value (e.g. a saved setting)
# instead of a number; the first option if the value isn't one of them.
choose_value() {
  local var="$1" question="$2" cur="$3" def=1 i=0 a
  shift 3
  local args=("$@")
  for ((a = 0; a < ${#args[@]}; a += 2)); do
    i=$((i + 1))
    [[ "${args[a]}" == "$cur" ]] && def=$i
  done
  choose "$var" "$question" "$def" "${args[@]}"
}

# y or n for ask_yn from a yes/no setting.
yn() { [[ "$1" == yes ]] && echo y || echo n; }

# -----------------------------------------------------------------------------
# Saved defaults: the answers of the last run for each flavor, in
# ${GH_CONF_DIR}/defaults-<flavor> (root only). Never passwords, the VM ID,
# the MAC address or the root login choices.
# -----------------------------------------------------------------------------
SAVED_KEYS=(SETTINGS_MODE MACHINE_TYPE BIOS DISK_SIZE DISK_CACHE STORAGE HN CPU_TYPE CORE_COUNT
  RAM_SIZE BRG VLAN MTU DISPLAY_TYPE KEYBOARD VERBOSE START_VM SSH_KEY_SOURCE XRDP_FLAGS
  FIREFOX_DEB REMOVE_SNAP INSTALL_BRAVE INSTALL_KEEPASSXC INSTALL_RUSTCONN RUN_DEPLOYER)

defaults_file() { echo "${GH_CONF_DIR}/defaults-${1:-$FLAVOR}"; }

# Read KEY=value lines; only the keys above are taken, and nothing is run.
load_defaults() {
  local f k v
  f="$(defaults_file)"
  [[ -r "$f" ]] || return 0
  while IFS='=' read -r k v; do
    [[ " ${SAVED_KEYS[*]} " == *" ${k} "* ]] || continue
    printf -v "$k" '%s' "$v"
  done <"$f"
  DEFAULTS_LOADED="$f"
}

save_defaults() {
  local f k
  f="$(defaults_file)"
  (
    umask 077
    mkdir -p "$GH_CONF_DIR"
    for k in "${SAVED_KEYS[@]}"; do printf '%s=%s\n' "$k" "${!k//$'\n'/}"; done >"$f"
  )
  msg_ok "Saved these settings as the defaults for the next ${DESKTOP_NAME} VM (${f}; no passwords)"
}

# Ask for the VM ID: the next free one, or any unused ID.
ask_vmid() {
  while true; do
    ask VMID "Virtual Machine ID" "$(get_valid_nextid)"
    if [[ ! "$VMID" =~ ^[0-9]+$ ]]; then
      echo " The ID must be a number."
    elif [[ -e "/etc/pve/qemu-server/${VMID}.conf" || -e "/etc/pve/lxc/${VMID}.conf" ]] \
      || ! pvesh get /cluster/nextid --vmid "$VMID" >/dev/null 2>&1; then
      echo " ID ${VMID} is already in use."
    else
      break
    fi
  done
}

select_ram() {
  local choice
  choose_value choice "Allocate RAM:" "$(case "$RAM_SIZE" in 4096|8192|12288|16384) echo "$RAM_SIZE" ;; *) echo custom ;; esac)" \
    4096 "4 GB" 8192 "8 GB" 12288 "12 GB" 16384 "16 GB" custom "Custom"
  if [[ "$choice" == "custom" ]]; then
    while true; do
      ask choice "RAM in MiB" "$RAM_SIZE"
      [[ "$choice" =~ ^[0-9]+$ && "$choice" -ge 1024 ]] && break
      echo " RAM must be a number of at least 1024 MiB."
    done
  fi
  RAM_SIZE="$choice"
}

select_storage() {
  local args=() name type def=1 i=0
  while read -r name type; do
    i=$((i + 1))
    args+=("$name" "$name ($type)")
    [[ "$name" == "$STORAGE" ]] && def=$i
  done < <(pvesm status -content images | awk 'NR>1 {print $1, $2}')
  ((i > 0)) || { msg_error "No storage supports VM disk images."; exit 1; }
  choose STORAGE "Storage for the VM disk:" "$def" "${args[@]}"
}

# Warn when the VM falls short of what the Claude Code deployer needs:
# CPU type host (Cowork runs its own VM: nested virtualization), about 40 GB
# of disk and 8 GB of RAM. Only warns; the VM works without Claude Code.
claude_needs_warnings() {
  local n=0
  if [[ "$CPU_TYPE" != host ]]; then
    msg_warn "CPU type ${CPU_TYPE}: Claude Desktop's Cowork won't run (it needs CPU type host for nested virtualization)."; n=1
  fi
  if ((DISK_SIZE < 40)); then
    msg_warn "${DISK_SIZE} GiB disk: the Claude Code deployer wants about 40 GB (Claude Desktop, Cowork's VM and the dev tools)."; n=1
  fi
  if ((RAM_SIZE < 8192)); then
    msg_warn "${RAM_SIZE} MiB RAM: the Claude Code deployer wants at least 8 GB."; n=1
  fi
  ((n == 0)) || echo "   These only matter if you install Claude Code in this VM."
  return 0
}

default_settings() {
  ask_vmid
  # Fall back to the storage picker if local-lvm does not exist on this host.
  pvesm status -storage "$STORAGE" >/dev/null 2>&1 || select_storage
  while ! ip link show "$BRG" >/dev/null 2>&1; do
    ask BRG "Bridge ${BRG} does not exist on this host; bridge to use" "vmbr0"
  done
  select_ram
  ask_mac
  claude_needs_warnings
}

# True if MAC $1 is used by any VM or container in the cluster other than
# VM $2 (pass the VM being modified, or nothing for a new VM).
mac_in_use() {
  local mac="$1" skip="${2:-}" f
  for f in /etc/pve/nodes/*/qemu-server/*.conf /etc/pve/nodes/*/lxc/*.conf; do
    [[ -e "$f" ]] || continue
    [[ -n "$skip" && "$f" == */qemu-server/"${skip}".conf ]] && continue
    if grep -qi -- "$mac" "$f"; then
      echo "$(basename "$f" .conf) ($(basename "$(dirname "$f")"))"
      return 0
    fi
  done
  return 1
}

# Optionally use a preset MAC address instead of the generated one.
#   ask_mac [VMID being modified]
# Checks the format, that it is a unicast address, that no other guest on
# the cluster uses it, and warns if the address is already seen on the LAN.
ask_mac() {
  local skip="${1:-}" mac used
  if ! ask_yn "Use a preset MAC address? (n = generated ${MAC})" n; then
    return 0
  fi
  while true; do
    ask mac "MAC address (format AA:BB:CC:DD:EE:FF)" ""
    mac="${mac^^}"; mac="${mac//-/:}"
    if [[ ! "$mac" =~ ^([0-9A-F]{2}:){5}[0-9A-F]{2}$ ]]; then
      echo " That is not a valid MAC address."; continue
    fi
    if (( 0x${mac:0:2} & 1 )); then
      echo " That is a multicast address (first byte is odd); use a unicast address."; continue
    fi
    if [[ "$mac" == "00:00:00:00:00:00" ]]; then
      echo " 00:00:00:00:00:00 is not allowed."; continue
    fi
    if used="$(mac_in_use "$mac" "$skip")"; then
      echo " ${mac} is already used by guest ${used}."; continue
    fi
    if ip neigh show 2>/dev/null | grep -qi -- "$mac" || bridge fdb show 2>/dev/null | grep -qi -- "$mac"; then
      msg_warn "${mac} is currently active on the network (another device may be using it)."
      ask_yn "Use it anyway?" n || continue
    fi
    MAC="$mac"
    msg_ok "Using MAC address ${MAC}"
    return 0
  done
}

# Ask for a positive whole number (with a minimum) until it is valid.
ask_number() {
  local var="$1" question="$2" def="$3" min="$4" v
  while true; do
    ask v "$question" "$def"
    v="${v%[gG]}"
    if [[ "$v" =~ ^[0-9]+$ ]] && ((v >= min)); then printf -v "$var" '%s' "$v"; return 0; fi
    echo " Please enter a whole number of at least ${min}."
  done
}

advanced_settings() {
  local v
  echo
  echo " ${BOLD}Advanced settings${CL} (press Enter to keep the value in brackets)"
  ask_vmid
  choose_value MACHINE_TYPE "Machine type:" "$MACHINE_TYPE" q35 "Q35 (modern, PCIe)" i440fx "i440fx (legacy)"
  choose_value BIOS "Firmware:" "$BIOS" ovmf "UEFI (OVMF)" seabios "Legacy BIOS (SeaBIOS)"
  ask_number DISK_SIZE "Disk size in GiB" "$DISK_SIZE" 15
  choose_value DISK_CACHE "Disk cache:" "$DISK_CACHE" none "None" writethrough "Write through" writeback "Write back" directsync "Direct sync"
  select_storage
  ask HN "Hostname" "$HN"
  HN="$(echo "${HN,,}" | tr -d ' ')"
  choose_value CPU_TYPE "CPU model:" "$CPU_TYPE" host "host (best performance; needed for Claude Desktop's Cowork)" \
    x86-64-v2-AES "x86-64-v2-AES (Proxmox's default; allows live migration)" kvm64 "kvm64 (most compatible)"
  ask_number CORE_COUNT "CPU cores" "$CORE_COUNT" 1
  select_ram
  ask BRG "Bridge" "$BRG"
  ask_mac
  ask v "VLAN tag (blank = none)" "${VLAN#,tag=}"
  VLAN="${v:+,tag=$v}"
  ask v "Interface MTU (blank = default)" "${MTU#,mtu=}"
  MTU="${v:+,mtu=$v}"
  choose_value DISPLAY_TYPE "Display:" "$DISPLAY_TYPE" virtio "VirtIO-GPU" std "Standard VGA" qxl "SPICE (qxl)"
  ask KEYBOARD "Console keyboard layout (blank = Proxmox default)" "$KEYBOARD"
  if ask_yn "Verbose mode (show command output)?" "$(yn "$VERBOSE")"; then VERBOSE="yes"; else VERBOSE="no"; fi
  if ask_yn "Start the VM and run the full setup when it is created?" "$(yn "$START_VM")"; then START_VM="yes"; else START_VM="no"; fi
  claude_needs_warnings
  ask_yn "Ready to create the VM with these settings?" y || advanced_settings
}

# Ask for a password twice (typing is hidden) until both entries match.
#   ask_password "Prompt" [password it must differ from]
# The result is left in PASSWORD_RESULT.
ask_password() {
  local prompt="$1" forbidden="${2:-}" p1 p2
  while true; do
    read -r -s -p " ${prompt}: " p1; echo
    read -r -s -p " Confirm password: " p2; echo
    if [[ -z "$p1" ]]; then
      echo " Password cannot be empty."
    elif [[ "$p1" != "$p2" ]]; then
      echo " Passwords do not match; try again."
    elif [[ -n "$forbidden" && "$p1" == "$forbidden" ]]; then
      echo " The root password must be different from ${VM_USER}'s password."
    else
      PASSWORD_RESULT="$p1"; return 0
    fi
  done
}

# Questions about the guest setup (password, SSH, remote desktop).
post_install_settings() {
  echo
  echo " ${BOLD}Guest setup${CL}"
  ask_password "Password for user '${VM_USER}'"
  VM_PASSWORD="$PASSWORD_RESULT"
  ask_ssh_and_root
  ask_xrdp_and_browsers
  ask_deployer
}

# Whether to run the Claude Code deployer (claude-code-install-scripts) in
# the VM once it's built. It asks its own questions, so it runs over SSH
# in this terminal. Cowork, in Claude Desktop, needs nested virtualization,
# which needs CPU type host.
ask_deployer() {
  echo " The Claude Code deployer sets up Claude Code, Claude Desktop and the dev tools in"
  echo " the VM. It runs at the end, over SSH in this window, and asks its own questions."
  if ! ask_yn "Run the Claude Code deployer in the VM when it's ready?" "$(yn "$RUN_DEPLOYER")"; then
    RUN_DEPLOYER="no"; return 0
  fi
  RUN_DEPLOYER="yes"
  if [[ "$CPU_TYPE" != host ]]; then
    echo " Cowork (in Claude Desktop) runs its own small VM, which needs CPU type 'host' here."
    if ask_yn "Use CPU type host for this VM (currently ${CPU_TYPE})?" y; then CPU_TYPE="host"; fi
  fi
  if ((DISK_SIZE < 40)); then
    if ask_yn "The deployer wants about 40 GB of disk. Use 40 GiB (currently ${DISK_SIZE})?" y; then DISK_SIZE="40"; fi
  fi
  if ((RAM_SIZE < 8192)); then
    if ask_yn "The deployer wants at least 8 GB of RAM. Use 8192 MiB (currently ${RAM_SIZE})?" y; then RAM_SIZE="8192"; fi
  fi
  claude_needs_warnings
}

# SSH key, PermitRootLogin and root password questions.
ask_ssh_and_root() {
  # Optional public key: a file path on this host, or the key pasted in.
  local key default_key
  # The saved answer if there is one (even blank = skip), else the host's first key.
  if [[ -n "$DEFAULTS_LOADED" ]]; then default_key="$SSH_KEY_SOURCE"
  else default_key="$(ls /root/.ssh/id_*.pub 2>/dev/null | head -n1 || true)"; fi
  ask key "SSH public key file or pasted key (blank = skip)" "$default_key"
  SSH_KEY_SOURCE="$key"
  if [[ -n "$key" && -f "$key" ]]; then
    SSH_PUBKEY="$(cat "$key")"
  elif [[ "$key" =~ ^(ssh-|ecdsa-|sk-) ]]; then
    SSH_PUBKEY="$key"
  elif [[ -n "$key" ]]; then
    msg_warn "That input is neither a file nor a public key; skipping key upload."
  fi

  if ask_yn "Set 'PermitRootLogin yes' in the SSH server config?" n; then
    echo
    echo " ${YW}WARNING:${CL} PermitRootLogin yes lets anyone who can reach port 22 try to log in"
    echo " as root. With a password this is a common target for brute-force attacks."
    echo " Only use it on a trusted, isolated network, and prefer key-based login."
    if ask_yn "Enable PermitRootLogin yes anyway?" n; then PERMIT_ROOT="yes"; fi
  fi
  if [[ "$PERMIT_ROOT" == "yes" ]]; then
    msg_warn "PermitRootLogin yes will be enabled. Use only on a trusted network."
  fi

  # Optional root password. Ubuntu leaves root without one (locked).
  if ask_yn "Set a root password? (must be different from ${VM_USER}'s)" n; then
    ask_password "Password for root" "$VM_PASSWORD"
    ROOT_PW="$PASSWORD_RESULT"
  elif [[ "$PERMIT_ROOT" == "yes" && -z "$SSH_PUBKEY" ]]; then
    msg_warn "PermitRootLogin yes without a root password or SSH key: root still cannot log in over SSH."
  fi
}

ask_xrdp_and_browsers() {
  ask_rdp_options
  ask_snap_and_browsers
}

# Separate choices: Firefox from Mozilla, snap removed entirely, Brave,
# KeePassXC and RustConn.
# Removing snap removes the Firefox snap too, so it brings Mozilla's Firefox.
ask_snap_and_browsers() {
  local was_ff="$FIREFOX_DEB" was_snap="$REMOVE_SNAP" was_brave="$INSTALL_BRAVE"
  local was_kp="$INSTALL_KEEPASSXC" was_rc="$INSTALL_RUSTCONN"
  FIREFOX_DEB="no"; REMOVE_SNAP="no"; INSTALL_BRAVE="no"; INSTALL_KEEPASSXC="no"; INSTALL_RUSTCONN="no"
  echo " Snap removal takes out every snap and snapd itself, and blocks snapd from coming back."
  [[ "$FLAVOR" != ubuntu ]] || echo " On Ubuntu that includes the App Center and the firmware updater."
  if ask_yn "Remove snap completely (Firefox then comes from Mozilla's APT repository)?" "$(yn "$was_snap")"; then
    REMOVE_SNAP="yes"; FIREFOX_DEB="yes"
  elif ask_yn "Replace only the Firefox snap with Firefox from Mozilla's APT repository (snap stays)?" "$(yn "$was_ff")"; then
    FIREFOX_DEB="yes"
  fi
  if ask_yn "Install Brave + Brave Origin?" "$(yn "$was_brave")"; then INSTALL_BRAVE="yes"; fi
  if ask_yn "Install KeePassXC (password manager, from the Ubuntu archive)?" "$(yn "$was_kp")"; then INSTALL_KEEPASSXC="yes"; fi
  if ask_yn "Install RustConn (SSH/RDP/VNC connection manager, from its own APT repository)?" "$(yn "$was_rc")"; then INSTALL_RUSTCONN="yes"; fi
}

# xrdp flags on Lubuntu and Kubuntu. GNOME Remote Desktop (Ubuntu) has none to ask.
ask_rdp_options() {
  local was="$XRDP_FLAGS"
  XRDP_FLAGS=""
  if [[ "$RDP_KIND" == grd ]]; then
    echo " Remote desktop: GNOME Remote Desktop (RDP on port 3389). Connect as '${VM_USER}' with"
    echo " ${VM_USER}'s password, then log in again at the Ubuntu login screen."
    return 0
  fi
  if ask_yn "xrdp: enable sound redirection (-s)?" "$([[ "$was" == *-s* ]] && echo y || echo n)"; then XRDP_FLAGS+="-s "; fi
  if ask_yn "xrdp: customise the login screen (-l)?" "$([[ "$was" == *-l* ]] && echo y || echo n)"; then XRDP_FLAGS+="-l "; fi
  XRDP_FLAGS="${XRDP_FLAGS% }"
}

# -----------------------------------------------------------------------------
# 4. Create the VM
# -----------------------------------------------------------------------------
create_vm() {
  msg_info "Creating ${DESKTOP_NAME} ${UBUNTU_SERIES} VM ${VMID} (${HN})"
  local machine_opt="" cache_opt="" kb_opt="" tags="ubuntu-vm;${FLAVOR}"
  [[ "$MACHINE_TYPE" == "q35" ]] && machine_opt="--machine q35"
  [[ "$DISK_CACHE" != "none" ]] && cache_opt=",cache=${DISK_CACHE}"
  [[ -n "$KEYBOARD" ]] && kb_opt="--keyboard ${KEYBOARD}"

  # The system disk is imported from the cloud image, then grown to size.
  # shellcheck disable=SC2086  # optional flags are intentionally word-split
  qm create "$VMID" --name "$HN" --ostype l26 $machine_opt --bios "$BIOS" \
    --cpu "$CPU_TYPE" --cores "$CORE_COUNT" --memory "$RAM_SIZE" \
    --net0 "virtio,bridge=${BRG},macaddr=${MAC}${VLAN}${MTU}" \
    --scsihw virtio-scsi-single \
    --scsi0 "${STORAGE}:0,import-from=${IMAGE_PATH},discard=on,ssd=1,iothread=1${cache_opt}" \
    --boot order=scsi0 \
    --agent enabled=1 --vga "$DISPLAY_TYPE" --serial0 socket --tablet 1 --onboot 0 \
    --tags "$tags" --description "${DESKTOP_NAME} ${UBUNTU_SERIES} desktop, created by ubuntu-vm.sh" \
    $kb_opt >/dev/null
  VM_CREATED="yes"

  if [[ "$BIOS" == "ovmf" ]]; then
    qm set "$VMID" --efidisk0 "${STORAGE}:1,efitype=4m,pre-enrolled-keys=1" >/dev/null
  fi
  qm disk resize "$VMID" scsi0 "${DISK_SIZE}G" >/dev/null
  msg_ok "Created VM ${BL}${VMID}${CL} (${HN}) with a ${DISK_SIZE} GiB disk from the cloud image"

  write_cloud_init
}

# cloud-init first-boot config: create sadmin (password stored as a SHA-512
# hash only), allow SSH password login, install the guest agent + SSH server.
# Everything else is done later through the guest agent.
write_cloud_init() {
  local hash snippet_dir
  msg_info "Writing the cloud-init configuration"
  hash="$(printf '%s' "$VM_PASSWORD" | openssl passwd -6 -stdin)"
  snippet_dir="$(dirname "$(pvesm path "${SNIPPET_STORAGE}:snippets/x.yaml")")"
  mkdir -p "$snippet_dir"
  SNIPPET_PATH="${snippet_dir}/ubuntu-vm-${VMID}-user.yaml"
  (
    umask 077
    cat >"$SNIPPET_PATH" <<EOF
#cloud-config
hostname: ${HN}
users:
  - name: ${VM_USER}
    gecos: ${VM_USER}
    groups: [adm, sudo, plugdev, audio, video]
    shell: /bin/bash
    lock_passwd: false
    passwd: '${hash}'
ssh_pwauth: true
package_update: true
packages:
  - qemu-guest-agent
  - openssh-server
runcmd:
  - [systemctl, enable, --now, qemu-guest-agent]
EOF
  )
  qm set "$VMID" --ide2 "${STORAGE}:cloudinit" \
    --cicustom "user=${SNIPPET_STORAGE}:snippets/$(basename "$SNIPPET_PATH")" \
    --ipconfig0 ip=dhcp >/dev/null
  msg_ok "cloud-init will create ${VM_USER} and install the guest agent on first boot"
}

# -----------------------------------------------------------------------------
# 5. First boot: wait for cloud-init and the guest agent
# -----------------------------------------------------------------------------
# Abort: optionally stop and destroy the VM this script created (with its
# disks), then exit. The cached image and the log are kept.
abort_install() {
  local reason="$1" ans
  echo
  msg_warn "$reason"
  if [[ -n "${VMID:-}" && -e "/etc/pve/qemu-server/${VMID}.conf" && "${VM_CREATED:-no}" == "yes" ]]; then
    read -r -p " Delete VM ${VMID} (${HN}) and all its disks? [y/N]: " ans
    if [[ "${ans,,}" == y || "${ans,,}" == yes ]]; then
      msg_info "Stopping VM ${VMID}"
      qm stop "$VMID" >/dev/null 2>&1 || true
      msg_info "Destroying VM ${VMID} and its disks"
      if qm destroy "$VMID" --purge 1 --destroy-unreferenced-disks 1 >/dev/null 2>&1; then
        msg_ok "VM ${VMID} and its disks were removed"
      else
        msg_error "Could not destroy VM ${VMID}; remove it in the web UI."
      fi
    else
      msg_ok "VM ${VMID} was left as it is."
    fi
  fi
  [[ -n "$SNIPPET_PATH" ]] && rm -f "$SNIPPET_PATH"
  echo "   The cached cloud image stays in ${IMAGE_CACHE_DIR}. Log: ${LOG_FILE}"
  offer_upload
  exit 1
}

guest_agent_up() { qm guest cmd "$VMID" ping >/dev/null 2>&1; }

# Save a PNG screenshot of the VM console into the log directory, so a
# problem can be diagnosed afterwards. Never fatal.
SHOT_NO=0
screenshot() {
  SHOT_NO=$((SHOT_NO + 1))
  local file
  file="${LOG_DIR}/vm${VMID}-$(date +%H%M%S)-${SHOT_NO}-$1.png"
  if pvesh create "/nodes/$(hostname)/qemu/${VMID}/monitor" \
    --command "screendump ${file} -f png" >/dev/null 2>&1 && [[ -s "$file" ]]; then
    chmod 600 "$file"
    echo "   screenshot: ${file}"
    SHOTS+=("$file")
  fi
  return 0
}

# Wait up to $1 seconds for the guest agent, printing a status line every
# 30 seconds (elapsed time and packets received from the VM).
wait_for_agent() {
  local timeout="$1" start now rx last=-30
  start=$(date +%s)
  while true; do
    now=$(date +%s)
    if guest_agent_up; then
      msg_ok "Guest agent is answering after $((now - start))s"
      return 0
    fi
    if ((now - start >= timeout)); then return 1; fi
    if ((now - start - last >= 30)); then
      last=$((now - start))
      rx=$(cat "/sys/class/net/tap${VMID}i0/statistics/rx_packets" 2>/dev/null || echo 0)
      printf ' [%02d:%02d] VM %s | packets from VM: %s | waiting for cloud-init + guest agent\n' \
        $((last / 60)) $((last % 60)) "$(qm status "$VMID" | awk '{print $2}')" "$rx"
    fi
    sleep 5
  done
}

first_boot() {
  local ans
  qm start "$VMID"
  msg_ok "Started VM ${VMID}"
  msg_info "First boot: cloud-init creates ${VM_USER} and installs the guest agent (usually 2-5 minutes)"
  while ! wait_for_agent 900; do
    screenshot no-agent
    msg_warn "The guest agent has not answered after 15 minutes."
    echo "   Check the VM console (or the screenshot above) for errors, e.g. no network."
    read -r -p " Keep waiting another 15 minutes? [Y/n]: " ans
    [[ "${ans,,}" == n* ]] && abort_install "Stopped waiting for the guest agent."
  done
  # cloud-init may still be finishing package installs; let it complete.
  GUEST_PROGRESS_FILE=/var/log/cloud-init-output.log guest_run "Waiting for cloud-init to finish" <<'EOF'
cloud-init status --wait >/dev/null || true
EOF
}

# Reboot and wait for the agent again (used to confirm the desktop boots).
reboot_and_wait() {
  msg_info "Rebooting VM ${VMID}"
  qm reboot "$VMID" --timeout 180 >/dev/null 2>&1 || { qm stop "$VMID" >/dev/null; qm start "$VMID"; }
  wait_for_agent 600 || abort_install "The VM did not come back after the reboot."
}

# -----------------------------------------------------------------------------
# 6. Post-install through the guest agent
# -----------------------------------------------------------------------------
# Run a bash script inside the guest as root. The script text is sent on
# stdin so passwords never appear on a command line. While it runs, a live
# line shows the elapsed time and the latest line of the guest log, so it is
# clear the script has not hung.
#   guest_run "Description" <<'EOF' ... EOF
#   GUEST_PROGRESS_FILE=/path guest_run ...   (log file to show; default GUEST_LOG)
guest_run() {
  local desc="$1" json pid status code out start now elapsed last_peek=-10 latest="" cols
  local progress_file="${GUEST_PROGRESS_FILE:-$GUEST_LOG}"
  msg_info "$desc"
  json="$(qm guest exec "$VMID" --synchronous 0 --pass-stdin 1 -- \
    /usr/bin/env DEBIAN_FRONTEND=noninteractive TERM=dumb \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    bash -s)" || true
  pid="$(perl -MJSON -0777 -ne 'my $j = eval { decode_json($_) } || {}; print $j->{pid} // ""' <<<"$json")"
  if [[ -z "$pid" ]]; then
    msg_error "${desc}: could not start the command in the guest."
    return 1
  fi

  start=$(date +%s)
  cols=$(tput cols 2>/dev/null || echo 80)
  while true; do
    status="$(qm guest exec-status "$VMID" "$pid" 2>/dev/null || echo '{}')"
    if [[ "$(perl -MJSON -0777 -ne 'my $j = eval { decode_json($_) } || {}; print $j->{exited} ? 1 : 0' <<<"$status")" == 1 ]]; then
      break
    fi
    now=$(date +%s); elapsed=$((now - start))
    if ((elapsed > 7200)); then
      printf '\r\033[K' >/dev/tty
      msg_error "${desc}: still running after 2 hours; giving up."
      return 1
    fi
    if ((elapsed - last_peek >= 10)); then
      last_peek=$elapsed
      latest="$(guest_tail "$progress_file")"
    fi
    printf '\r\033[K   [%02d:%02d] %s' $((elapsed / 60)) $((elapsed % 60)) \
      "${latest:0:$((cols - 14))}" >/dev/tty
    sleep 2
  done
  printf '\r\033[K' >/dev/tty
  elapsed=$(( $(date +%s) - start ))

  code="$(perl -MJSON -0777 -ne 'my $j = decode_json($_); print exists $j->{exitcode} ? $j->{exitcode} : "unknown"' <<<"$status")"
  out="$(perl -MJSON -0777 -ne 'my $j = decode_json($_); print $j->{"out-data"} // ""; print $j->{"err-data"} // ""' <<<"$status")"
  if [[ "$VERBOSE" == "yes" && -n "$out" ]]; then echo "$out"; fi
  if [[ "$code" != "0" ]]; then
    msg_error "${desc} failed (exit ${code}). Last output:"
    echo "$out" | tail -n 20 >&2
    return 1
  fi
  msg_ok "${desc} ($((elapsed / 60))m $((elapsed % 60))s)"
}

# Latest non-empty line of a log file inside the guest (apt progress uses
# carriage returns, so those count as line breaks). Empty if unavailable.
guest_tail() {
  qm guest exec "$VMID" --timeout 10 -- sh -c \
    "tail -c 600 '$1' 2>/dev/null | tr '\r' '\n' | grep -v '^[[:space:]]*\$' | tail -n 1" 2>/dev/null \
    | perl -MJSON -0777 -ne 'my $j = eval { decode_json($_) } || {}; my $o = $j->{"out-data"} // ""; $o =~ s/[^[:print:]]//g; print $o' \
    || true
}

post_install() {
  install_desktop
  install_nala_upgrade
  configure_ssh
  enable_agent
  install_remote_desktop "$VM_PASSWORD" || msg_warn "Remote desktop setup failed; see ${GUEST_LOG} in the VM. Continuing."
  install_browsers
}

# Firefox, snap, Brave, KeePassXC and RustConn, as chosen. Firefox goes first: removing snap would
# otherwise leave no browser.
install_browsers() {
  if [[ "$FIREFOX_DEB" == yes ]]; then
    install_firefox_deb || msg_warn "Installing Firefox from Mozilla failed; see ${GUEST_LOG} in the VM. Continuing."
  fi
  if [[ "$REMOVE_SNAP" == yes ]]; then
    remove_snap || msg_warn "Removing snap failed; see ${GUEST_LOG} in the VM. Continuing."
  fi
  if [[ "$INSTALL_BRAVE" == yes ]]; then
    install_brave || msg_warn "Brave install failed; see ${GUEST_LOG} in the VM. Continuing."
  fi
  if [[ "$INSTALL_KEEPASSXC" == yes ]]; then
    install_keepassxc || msg_warn "KeePassXC install failed; see ${GUEST_LOG} in the VM. Continuing."
  fi
  if [[ "$INSTALL_RUSTCONN" == yes ]]; then
    install_rustconn || msg_warn "RustConn install failed; see ${GUEST_LOG} in the VM. Continuing."
  fi
  return 0
}

install_desktop() {
  guest_run "Installing the ${DESKTOP_NAME} desktop (${DESKTOP_PKG}, about 1-3 GB of downloads)" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
apt-get update
apt-get install -y ${DESKTOP_PKG} ${DESKTOP_EXTRA} linux-generic
systemctl set-default graphical.target
# Groups the desktop installer gives the first user (they exist only now).
for g in lpadmin sambashare dip; do
  if getent group "\$g" >/dev/null; then usermod -aG "\$g" ${VM_USER}; fi
done
EOF
}

install_nala_upgrade() {
  guest_run "Installing nala" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
apt-get update
apt-get install -y nala
EOF

  guest_run "Upgrading the system with nala (this can take a while)" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
nala upgrade -y
EOF
}

configure_ssh() {
  # OpenSSH: key upload and optional PermitRootLogin. Values are passed in as
  # shell variables at the top of the script so quoting stays safe.
  guest_run "Configuring OpenSSH server" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
VM_USER=$(printf '%q' "$VM_USER")
SSH_PUBKEY=$(printf '%q' "$SSH_PUBKEY")
PERMIT_ROOT=$(printf '%q' "$PERMIT_ROOT")
ROOT_PW=$(printf '%q' "$ROOT_PW")

apt-get install -y openssh-server
add_key() {   # add_key <home> <owner>
  install -d -m 700 -o "\$2" -g "\$2" "\$1/.ssh"
  grep -qxF "\$SSH_PUBKEY" "\$1/.ssh/authorized_keys" 2>/dev/null || echo "\$SSH_PUBKEY" >>"\$1/.ssh/authorized_keys"
  chown "\$2:\$2" "\$1/.ssh/authorized_keys"; chmod 600 "\$1/.ssh/authorized_keys"
}
if [ -n "\$SSH_PUBKEY" ]; then
  add_key "/home/\$VM_USER" "\$VM_USER"
  [ "\$PERMIT_ROOT" = yes ] && add_key /root root
fi
if [ "\$PERMIT_ROOT" = yes ]; then
  echo "PermitRootLogin yes" >/etc/ssh/sshd_config.d/10-permit-root-login.conf
fi
if [ -n "\$ROOT_PW" ]; then
  # Refuse a root password equal to the user's (also catches it on reruns,
  # where the script does not know the user's password).
  H="\$(getent shadow "\$VM_USER" | cut -d: -f2)"
  if [ -n "\$H" ] && [ "\$(ROOT_PW="\$ROOT_PW" perl -e 'print crypt(\$ENV{ROOT_PW}, \$ARGV[0])' "\$H")" = "\$H" ]; then
    echo "ERROR: the root password is the same as \$VM_USER's; root password NOT changed." >&2
    exit 3
  fi
  echo "root:\$ROOT_PW" | chpasswd
fi
systemctl enable --now ssh
systemctl restart ssh
EOF
}

enable_agent() {
  guest_run "Enabling qemu-guest-agent" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
apt-get install -y qemu-guest-agent
systemctl enable qemu-guest-agent || true   # static unit on Ubuntu; started by udev
EOF
}

# Find the newest xrdp-installer-X.Y.zip on c-nergy.be (fallback: 1.6).
latest_xrdp_url() {
  local url
  url="$(curl -fsSL "$XRDP_PRODUCTS_URL" 2>/dev/null \
    | grep -oE 'https?://(www\.)?c-nergy\.be/downloads/xRDP/xrdp-installer-[0-9.]+\.zip' \
    | sort -uV | tail -n1)" || true
  echo "${url:-$XRDP_FALLBACK_URL}"
}

# Remote desktop for the flavor: xrdp, or GNOME Remote Desktop (needs the
# password for RDP connections: sadmin's).
install_remote_desktop() {
  if [[ "$RDP_KIND" == grd ]]; then install_grd "$1"; else install_xrdp; fi
}

# GNOME Remote Desktop in "remote login" mode: the system daemon answers RDP
# on port 3389 with no one logged in and hands the connection to the GDM
# login screen. It needs a TLS certificate (self-signed here) readable by its
# own user, and one set of RDP credentials: sadmin and sadmin's password,
# which grdctl reads from stdin so they stay off the command line. Also turns
# off GNOME's first-login wizard and automatic suspend, which would make the
# VM stop answering RDP and the guest agent.
install_grd() {
  guest_run "Setting up GNOME Remote Desktop (RDP)" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
VM_USER=$(printf '%q' "$VM_USER")
P=$(printf '%q' "$1")
apt-get install -y gnome-remote-desktop openssl
GRD_HOME="\$(getent passwd gnome-remote-desktop | cut -d: -f6)"
[ -n "\$GRD_HOME" ] || { echo "no gnome-remote-desktop user"; exit 1; }
D="\$GRD_HOME/.local/share/gnome-remote-desktop"
sudo -u gnome-remote-desktop mkdir -p "\$D"
if [ ! -s "\$D/tls.key" ] || [ ! -s "\$D/tls.crt" ]; then
  sudo -u gnome-remote-desktop openssl req -new -newkey rsa:4096 -days 3650 -nodes -x509 \
    -subj "/CN=\$(hostname)" -keyout "\$D/tls.key" -out "\$D/tls.crt"
fi
grdctl --system rdp set-tls-key "\$D/tls.key"
grdctl --system rdp set-tls-cert "\$D/tls.crt"
${GRD_SET_CREDENTIALS_FN}
grd_set_credentials "\$VM_USER" "\$P"
grdctl --system rdp enable
systemctl enable gnome-remote-desktop.service
systemctl restart gnome-remote-desktop.service
# No first-login wizard for sadmin, and no automatic suspend (for every user and the login screen).
install -d -o "\$VM_USER" -g "\$VM_USER" "/home/\$VM_USER/.config"
sudo -u "\$VM_USER" touch "/home/\$VM_USER/.config/gnome-initial-setup-done"
cat >/usr/share/glib-2.0/schemas/90-ubuntu-vm.gschema.override <<'OVR'
[org.gnome.settings-daemon.plugins.power]
sleep-inactive-ac-type='nothing'
sleep-inactive-battery-type='nothing'
OVR
glib-compile-schemas /usr/share/glib-2.0/schemas
grdctl --system status
# It should be listening now; if not, show why.
for i in 1 2 3 4 5 6 7 8 9 10; do ss -ltn | grep -q ':3389 ' && break; sleep 1; done
if ! ss -ltn | grep -q ':3389 '; then
  echo "Nothing is listening on port 3389. Service log:"
  journalctl -u gnome-remote-desktop.service -b --no-pager | tail -n 30
  exit 1
fi
EOF
}

# Guest-side helper, pasted into the guest scripts that set the RDP credentials.
GRD_SET_CREDENTIALS_FN="$(cat <<'FN'
# Store GNOME Remote Desktop's RDP credentials (user $1, password $2) and
# check the daemon's store really has them: on some systems the stdin form
# stores nothing, and then every client gets "Credentials are not set". The
# check compares inside variables, so the password is never printed.
grd_set_credentials() {
  local u="$1" p="$2" got_u got_p
  grd_creds() { grdctl --system status --show-credentials 2>/dev/null | sed -n "s/^[[:space:]]*$1: //p"; }
  printf '%s\n%s\n' "$u" "$p" | grdctl --system rdp set-credentials >/dev/null 2>&1 || true
  got_u="$(grd_creds Username)"; got_p="$(grd_creds Password)"
  if [ "$got_u" != "$u" ] || [ "$got_p" != "$p" ]; then
    echo "The RDP credentials were not stored from stdin; setting them as arguments instead."
    grdctl --system rdp set-credentials "$u" "$p" >/dev/null
    got_u="$(grd_creds Username)"; got_p="$(grd_creds Password)"
  fi
  if [ "$got_u" != "$u" ] || [ "$got_p" != "$p" ]; then
    echo "Could not store the RDP credentials."
    return 1
  fi
  echo "RDP credentials stored for user $u."
  systemctl restart gnome-remote-desktop.service
}
FN
)"

# Show the remote desktop's state inside the guest: service, port 3389,
# firewall, sessions and its recent log. Never shows the RDP password.
check_rdp() {
  local v="$VERBOSE"
  VERBOSE="yes"   # guest_run prints the output only in verbose mode
  if [[ "$RDP_KIND" == grd ]]; then
    guest_run "Remote desktop diagnostics (GNOME Remote Desktop)" <<'EOF' || true
echo "== grdctl --system status"; grdctl --system status 2>&1
echo "== RDP credentials (the password is not shown)"
grdctl --system status --show-credentials 2>/dev/null | awk -F': ' '
  /^[[:space:]]*Username:/ {u=$2} /^[[:space:]]*Password:/ {p=$2}
  END {print "  user: " (u == "" || u == "(empty)" ? "NOT SET" : u); print "  password: " (p == "" || p == "(empty)" ? "NOT SET" : "set")}'
echo "== console sessions (remote login needs nobody logged in at the console)"
loginctl list-sessions --no-legend 2>/dev/null | awk '$4 == "seat0" {print "  " $3 " is logged in at the console (" $7 "): log out there before connecting"; n++} END {if (!n) print "  none"}' 
echo "== service"; systemctl status gnome-remote-desktop.service --no-pager -l 2>&1 | head -n 15
echo "== login screen"; systemctl is-active display-manager.service 2>&1
echo "== port 3389"; ss -ltnp 2>/dev/null | grep -E ':3389 ' || echo "nothing listening on port 3389"
echo "== firewall"; ufw status 2>/dev/null || echo "ufw not installed"
echo "== sessions"; loginctl list-sessions --no-legend 2>&1
echo "== log"; journalctl -u gnome-remote-desktop.service -b --no-pager 2>&1 | tail -n 40
EOF
  else
    guest_run "Remote desktop diagnostics (xrdp)" <<'EOF' || true
echo "== services"; systemctl is-active xrdp.service xrdp-sesman.service 2>&1
echo "== port 3389"; ss -ltnp 2>/dev/null | grep -E ':3389 ' || echo "nothing listening on port 3389"
echo "== firewall"; ufw status 2>/dev/null || echo "ufw not installed"
echo "== log"; journalctl -u xrdp.service -u xrdp-sesman.service -b --no-pager 2>&1 | tail -n 40
EOF
  fi
  VERBOSE="$v"
}

install_xrdp() {
  local url; url="$(latest_xrdp_url)"
  msg_ok "Using xrdp installer ${BL}${url}${CL}"
  # The c-nergy installer refuses to run as root and calls sudo itself, so
  # sadmin gets passwordless sudo for the duration of this step only.
  guest_run "Installing xrdp with the c-nergy installer" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
VM_USER=$(printf '%q' "$VM_USER")
URL=$(printf '%q' "$url")
FLAGS=$(printf '%q' "$XRDP_FLAGS")
SUDOERS=/etc/sudoers.d/99-xrdp-installer-temp
trap 'rm -f "\$SUDOERS"' EXIT

apt-get install -y unzip wget
echo "\$VM_USER ALL=(ALL) NOPASSWD:ALL" >"\$SUDOERS"; chmod 440 "\$SUDOERS"

WORK="/home/\$VM_USER/xrdp-installer"
rm -rf "\$WORK"; install -d -o "\$VM_USER" -g "\$VM_USER" "\$WORK"
cd "\$WORK"
sudo -u "\$VM_USER" wget -q "\$URL" -O xrdp-installer.zip
sudo -u "\$VM_USER" unzip -o -q xrdp-installer.zip
SCRIPT="\$(ls xrdp-installer-*.sh | sort -V | tail -n1)"
chmod +x "\$SCRIPT"
# shellcheck disable=SC2086
sudo -u "\$VM_USER" -H env XDG_CURRENT_DESKTOP=${XDG_DESKTOP} bash "./\$SCRIPT" \$FLAGS </dev/null
systemctl enable xrdp
EOF
  [[ "$FLAVOR" != lubuntu ]] || fix_lubuntu_xrdp_session
}

# xrdp sessions start without DESKTOP_SESSION, so Xsession's
# 60x11-common_xdg_path never adds /etc/xdg/xdg-Lubuntu: no Papirus icon
# theme (blank desktop icons) and LXQt's stock panel. Set it for xrdp
# sessions only (xrdp sets XRDP_SESSION); the console login is untouched.
fix_lubuntu_xrdp_session() {
  guest_run "Giving xrdp sessions Lubuntu's settings (icons, panel)" <<'EOF'
set -e
cat >/etc/X11/Xsession.d/59ubuntu-vm-xrdp-lubuntu <<'XS'
# Written by ubuntu-vm.sh. xrdp sessions don't set DESKTOP_SESSION, so
# 60x11-common_xdg_path would skip /etc/xdg/xdg-Lubuntu (icon theme, panel).
if [ -n "$XRDP_SESSION" ]; then
  DESKTOP_SESSION=Lubuntu
  XDG_SESSION_DESKTOP=Lubuntu
  export DESKTOP_SESSION XDG_SESSION_DESKTOP
fi
XS
chmod 644 /etc/X11/Xsession.d/59ubuntu-vm-xrdp-lubuntu
EOF
}

# Remove the Firefox snap and snapd, and install Firefox from Mozilla's own
# APT repository instead (pinned so Ubuntu's snap-installing transitional
# package and snapd never come back).
install_firefox_deb() {
  guest_run "Installing Firefox from Mozilla's APT repository (replacing the snap)" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
# Keep the desktop metapackage installed when firefox changes below.
apt-mark manual ${DESKTOP_PKG} >/dev/null 2>&1 || true

if command -v snap >/dev/null 2>&1; then
  snap remove --purge firefox || true
fi

# Block Ubuntu's firefox transitional package (it installs the snap).
cat >/etc/apt/preferences.d/firefox-no-snap <<'PIN'
Package: firefox*
Pin: release o=Ubuntu
Pin-Priority: -1
PIN

# Mozilla's repository, preferred over everything else for its packages.
install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg -o /etc/apt/keyrings/packages.mozilla.org.asc
echo "deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main" \
  >/etc/apt/sources.list.d/mozilla.list
cat >/etc/apt/preferences.d/mozilla <<'PIN'
Package: *
Pin: origin packages.mozilla.org
Pin-Priority: 1000
PIN

apt-get update
# Ubuntu's transitional package has a higher version (epoch), hence downgrades.
apt-get install -y --allow-downgrades firefox
apt-cache policy firefox | head -n 3
EOF
}

# Remove every snap, then snapd, its data and mounts, and pin snapd so no
# package (ubuntu-desktop recommends it) brings it back. Snaps are removed
# in rounds because a base or runtime can't go while an app still uses it.
remove_snap() {
  guest_run "Removing every snap and snapd" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
apt-mark manual ${DESKTOP_PKG} >/dev/null 2>&1 || true
if command -v snap >/dev/null 2>&1; then
  for round in 1 2 3 4 5 6; do
    left="\$(snap list 2>/dev/null | awk 'NR > 1 && \$1 != "snapd" {print \$1}')"
    [ -n "\$left" ] || break
    echo "Round \$round: \$(echo \$left)"
    for s in \$left; do snap remove --purge "\$s" || true; done
  done
  snap remove --purge snapd || true
fi
systemctl stop snapd.service snapd.socket snapd.seeded.service 2>/dev/null || true
systemctl disable snapd.service snapd.socket snapd.seeded.service 2>/dev/null || true
apt-get purge -y snapd || true
# Leftover snap mounts, then the data.
for m in \$(awk '\$2 ~ "^/snap/" {print \$2}' /proc/mounts | sort -r); do umount -l "\$m" || true; done
rm -rf /snap /var/snap /var/lib/snapd /var/cache/snapd /usr/lib/snapd /home/*/snap /root/snap
cat >/etc/apt/preferences.d/no-snapd <<'PIN'
Package: snapd
Pin: release a=*
Pin-Priority: -10
PIN
systemctl daemon-reload
if dpkg -s snapd >/dev/null 2>&1; then echo "snapd is still installed"; exit 1; fi
echo "snapd and every snap removed"
EOF
}

# Brave and Brave Origin, with Brave's official install script.
install_brave() {
  guest_run "Installing Brave" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
curl -fsS https://dl.brave.com/install.sh | sh
EOF
  guest_run "Installing Brave Origin" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
curl -fsS https://dl.brave.com/install.sh | FLAVOR=origin sh
EOF
}

install_keepassxc() {
  guest_run "Installing KeePassXC" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
apt-get update
apt-get install -y keepassxc
EOF
}

# RustConn's deb comes from the author's openSUSE Build Service repository
# (the one its install guide gives for Ubuntu). The deb, unlike the Flatpak,
# has no sandbox in the way of RDP connections.
install_rustconn() {
  guest_run "Installing RustConn" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
. /etc/os-release
REPO="https://download.opensuse.org/repositories/home:/totoshko88:/rustconn/xUbuntu_\${VERSION_ID}"
apt-get install -y curl gnupg
install -d -m 755 /etc/apt/keyrings
curl -fsSL "\${REPO}/Release.key" | gpg --dearmor --yes -o /etc/apt/keyrings/rustconn.gpg
echo "deb [signed-by=/etc/apt/keyrings/rustconn.gpg] \${REPO}/ /" >/etc/apt/sources.list.d/rustconn.list
apt-get update
apt-get install -y rustconn
EOF
}

# Show the VM's IPv4 address and check that SSH answers.
# The VM's first IPv4 address, from the guest agent (empty if unknown).
vm_ipv4() {
  qm guest cmd "$VMID" network-get-interfaces 2>/dev/null \
    | perl -MJSON -0777 -ne 'for my $i (@{decode_json($_)}) { next if $i->{name} eq "lo";
        for my $a (@{$i->{"ip-addresses"} || []}) { if ($a->{"ip-address-type"} eq "ipv4") { print $a->{"ip-address"}; exit } } }' || true
}

check_ssh() {
  local ip
  ip="$(vm_ipv4)"
  if [[ -z "$ip" ]]; then
    msg_warn "Could not read the VM's IP address from the guest agent."
    return 0
  fi
  VM_IP="$ip"
  if timeout 5 bash -c "</dev/tcp/${ip}/22" 2>/dev/null; then
    msg_ok "SSH is reachable: ${BL}ssh ${VM_USER}@${ip}${CL}"
  else
    msg_warn "SSH port 22 on ${ip} is not answering yet."
  fi
}

# Stop cloud-init from running again (it would reset hostname/users on
# clones), switch networking to NetworkManager, remove the cloud-init drive
# and the snippet with the password hash, then reboot once and check that the
# graphical login (SDDM, or GDM on Ubuntu) starts.
finalize() {
  guest_run "Disabling cloud-init for future boots" <<EOF
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
touch /etc/cloud/cloud-init.disabled
# Hand the network to NetworkManager (as on a normal desktop install) instead
# of the systemd-networkd config cloud-init wrote.
rm -f /etc/netplan/50-cloud-init.yaml
printf 'network:\n  version: 2\n  renderer: NetworkManager\n' >/etc/netplan/01-network-manager-all.yaml
chmod 600 /etc/netplan/01-network-manager-all.yaml
EOF
  qm set "$VMID" --delete cicustom,ide2 >/dev/null
  rm -f "$SNIPPET_PATH"
  msg_ok "Removed the cloud-init drive and config snippet"

  reboot_and_wait
  if guest_run "Checking that the graphical login is running" <<'EOF'
systemctl is-active --quiet display-manager
EOF
  then
    screenshot desktop-login
  else
    msg_warn "The display manager is not active; check the VM console."
  fi
  if ! guest_run "Checking that remote desktop listens on port 3389" <<'EOF'
for i in $(seq 1 30); do ss -ltn | grep -q ':3389 ' && exit 0; sleep 2; done
exit 1
EOF
  then
    msg_warn "Nothing listens on port 3389. Run the script again: Modify > rerun setup steps > Remote desktop diagnostics."
  fi
}

# Run the Claude Code deployer in the VM: fetch it with the guest agent, then
# run it over SSH with a terminal, since it asks questions (hostname, the
# Claude user, passwords...). Typing goes to the VM; hidden answers stay
# hidden. Afterwards, offer a snapshot.
run_claude_deployer() {
  local ip rc=0 known="${GH_CONF_DIR}/known_hosts" snap
  ensure_running || return 1
  for _ in $(seq 1 30); do ip="$(vm_ipv4)"; [[ -n "$ip" ]] && break; sleep 2; done
  if [[ -z "$ip" ]]; then msg_error "Could not read the VM's IP address; can't start the deployer."; return 1; fi
  guest_run "Fetching the Claude Code deployer" <<EOF || return 1
set -e
exec > >(tee -a ${GUEST_LOG}) 2>&1
command -v git >/dev/null || apt-get install -y git
D=/home/${VM_USER}/claude-code-install-scripts
if [ -d "\$D/.git" ]; then
  sudo -u ${VM_USER} git -C "\$D" pull --ff-only
else
  sudo -u ${VM_USER} git clone ${DEPLOYER_REPO} "\$D"
fi
EOF
  for _ in $(seq 1 30); do timeout 3 bash -c "</dev/tcp/${ip}/22" 2>/dev/null && break; sleep 2; done
  echo
  echo " ${BOLD}Claude Code deployer${CL}: connecting to ${VM_USER}@${ip} over SSH."
  echo " Enter ${VM_USER}'s password if SSH asks for it, and again for sudo. Then answer"
  echo " the deployer's questions. When it ends, you come back here."
  echo
  ( umask 077; mkdir -p "$GH_CONF_DIR" )
  ssh -t -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$known" "${VM_USER}@${ip}" \
    "sudo bash ~/claude-code-install-scripts/${DEPLOYER_SCRIPT}" || rc=$?
  echo
  if ((rc == 0)); then
    msg_ok "The Claude Code deployer finished"
  else
    msg_warn "The deployer ended with exit code ${rc} (or the VM rebooted). Rerun it with Modify > rerun setup steps."
  fi
  snap="claude-code"
  qm listsnapshot "$VMID" 2>/dev/null | grep -q -- "-> ${snap} \| ${snap} " && snap="claude-code-$(date +%Y%m%d-%H%M)"
  if ask_yn "Shut the VM down and take the snapshot '${snap}'?" y; then
    qm shutdown "$VMID" --timeout 180 >/dev/null 2>&1 || { msg_warn "Clean shutdown timed out; forcing stop."; qm stop "$VMID" >/dev/null; }
    if qm snapshot "$VMID" "$snap" --description "After the Claude Code deployer, $(date '+%F %T')" >/dev/null; then
      msg_ok "Snapshot '${snap}' created"
    fi
  fi
  return 0
}

# -----------------------------------------------------------------------------
# 7. Shut down and snapshot
# -----------------------------------------------------------------------------
shutdown_and_snapshot() {
  msg_info "Shutting down VM ${VMID}"
  qm shutdown "$VMID" --timeout 180 >/dev/null 2>&1 || {
    msg_warn "Clean shutdown timed out; forcing stop."
    qm stop "$VMID" >/dev/null
  }
  msg_ok "VM ${VMID} is stopped"

  msg_info "Taking snapshot '${SNAPSHOT_NAME}'"
  qm snapshot "$VMID" "$SNAPSHOT_NAME" \
    --description "Fresh ${DESKTOP_NAME} ${UBUNTU_SERIES} install: nala, upgrades, OpenSSH, qemu-guest-agent, $([[ "$RDP_KIND" == grd ]] && echo "GNOME Remote Desktop" || echo xrdp)$([[ "$FIREFOX_DEB" == yes ]] && echo ", Firefox (Mozilla deb)")$([[ "$REMOVE_SNAP" == yes ]] && echo ", no snap")$([[ "$INSTALL_BRAVE" == yes ]] && echo ", Brave, Brave Origin"). Created $(date '+%F %T')." >/dev/null
  msg_ok "Snapshot '${SNAPSHOT_NAME}' created"
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
# -----------------------------------------------------------------------------
# 8. Optional upload of the log and screenshots to a PRIVATE GitHub repo
# -----------------------------------------------------------------------------
# Settings live in ${GH_CONF_DIR} (mode 700): 'repo' holds owner/name and
# 'token' a fine-grained token with Contents read/write on that repo only.
# The token is sent from a header file, never on a command line, and the
# repo must be private because logs contain IPs, MACs and hostnames.
gh_api() {   # gh_api METHOD PATH [json-body-file]
  local hdr="${TEMP_DIR}/gh-headers"
  ( umask 077; printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\n' \
      "$(cat "${GH_CONF_DIR}/token")" >"$hdr" )
  if [[ -n "${3:-}" ]]; then
    curl -fsS -X "$1" -H @"$hdr" --data @"$3" "https://api.github.com$2"
  else
    curl -fsS -X "$1" -H @"$hdr" "https://api.github.com$2"
  fi
}

gh_setup() {
  local repo token private
  echo
  echo " Uploads go to a PRIVATE repository you create on GitHub (e.g. ubuntu-vm-logs),"
  echo " with a fine-grained token that has 'Contents: read and write' on that repo only."
  ask repo "Repository (owner/name)" "solchjg/ubuntu-vm-logs"
  read -r -s -p " Token (input hidden): " token; echo
  [[ -n "$token" ]] || { echo " No token given; skipping upload."; return 1; }
  ( umask 077; mkdir -p "$GH_CONF_DIR"; printf '%s\n' "$repo" >"${GH_CONF_DIR}/repo"; printf '%s' "$token" >"${GH_CONF_DIR}/token" )
  private="$(gh_api GET "/repos/${repo}" 2>/dev/null | perl -MJSON -0777 -ne 'print decode_json($_)->{private} ? "yes" : "no"')" || private=""
  if [[ "$private" != "yes" ]]; then
    msg_error "Could not confirm that ${repo} exists and is private with this token. Nothing saved."
    rm -f "${GH_CONF_DIR}/token" "${GH_CONF_DIR}/repo"
    return 1
  fi
  msg_ok "Upload settings saved in ${GH_CONF_DIR} (root only)"
}

upload_file() {   # upload_file local-path repo-path
  local body="${TEMP_DIR}/gh-body.json"
  perl -MJSON -MMIME::Base64 -0777 -e '
    open my $f, "<:raw", $ARGV[0] or die; local $/; my $d = <$f>;
    print encode_json({ message => "Add $ARGV[1]", content => encode_base64($d, "") });' "$1" "$2" >"$body"
  gh_api PUT "/repos/$(cat "${GH_CONF_DIR}/repo")/contents/$2" "$body" >/dev/null
}

offer_upload() {
  local folder f ok=0 total=0
  [[ -n "${LOG_FILE:-}" && -s "$LOG_FILE" ]] || return 0
  echo
  if [[ ! -s "${GH_CONF_DIR}/token" ]]; then
    ask_yn "Upload this log and screenshots to a private GitHub repo? (sets it up now)" n || return 0
    gh_setup || return 0
  else
    ask_yn "Upload this log and screenshots to $(cat "${GH_CONF_DIR}/repo")?" y || return 0
  fi
  folder="runs/$(basename "$LOG_FILE" .log)"
  for f in "$LOG_FILE" "${SHOTS[@]}"; do
    [[ -s "$f" ]] || continue
    total=$((total + 1))
    if upload_file "$f" "${folder}/$(basename "$f")"; then ok=$((ok + 1)); fi
  done
  if ((ok == total)); then
    msg_ok "Uploaded ${ok} file(s) to $(cat "${GH_CONF_DIR}/repo")/${folder}"
  else
    msg_warn "Uploaded ${ok} of ${total} file(s) to $(cat "${GH_CONF_DIR}/repo")/${folder}"
  fi
}

# -----------------------------------------------------------------------------
# 9. Modify an existing VM (rerun the script on a VM it created)
# -----------------------------------------------------------------------------
# Load the settings of an existing VM into the script's variables.
load_vm() {
  local cfg
  cfg="$(qm config "$VMID")"
  HN="$(sed -n 's/^name: //p' <<<"$cfg")"
  RAM_SIZE="$(sed -n 's/^memory: //p' <<<"$cfg")"
  CORE_COUNT="$(sed -n 's/^cores: //p' <<<"$cfg")"
  DISPLAY_TYPE="$(sed -n 's/^vga: \([^,]*\).*/\1/p' <<<"$cfg")"; DISPLAY_TYPE="${DISPLAY_TYPE:-std}"
  NET0="$(sed -n 's/^net0: //p' <<<"$cfg")"
  MAC="$(grep -oiE '([0-9a-f]{2}:){5}[0-9a-f]{2}' <<<"$NET0" | head -n1)"
  DISK_SIZE="$(sed -n 's/^scsi0: .*size=\([0-9]*\)G.*/\1/p' <<<"$cfg")"
  set_flavor "$(vm_flavor "$VMID")"
  VM_CREATED="no"   # never offer to destroy an existing VM on abort
}

# Start the VM if needed and wait for the guest agent.
ensure_running() {
  if [[ "$(qm status "$VMID" | awk '{print $2}')" != "running" ]]; then
    qm start "$VMID"
    msg_ok "Started VM ${VMID}"
  fi
  msg_info "Waiting for the guest agent"
  wait_for_agent 600 || { msg_error "The guest agent did not answer."; return 1; }
}

pending_note() {
  if [[ "$(qm status "$VMID" | awk '{print $2}')" == "running" ]]; then
    echo "   The VM is running: this change applies after its next full stop/start."
  fi
}

rerun_steps() {
  local step
  ensure_running || return 0
  while true; do
    echo
    choose step "Run which setup step on VM ${VMID}?" 10 \
      upgrade "Update packages (nala upgrade)" \
      ssh "SSH options and root password (asks again)" \
      password "Change ${VM_USER}'s password" \
      lxqtfix "Lubuntu: fix xrdp sessions with blank desktop icons" \
      xrdp "Set up remote desktop again ($([[ "$RDP_KIND" == grd ]] && echo "GNOME Remote Desktop" || echo xrdp))" \
      browsers "Apps: Firefox from Mozilla, remove snap, Brave, KeePassXC, RustConn (asks each)" \
      rdpcheck "Remote desktop diagnostics (status, port 3389, recent log)" \
      claude "Run the Claude Code deployer (interactive, over SSH)" \
      desktop "Reinstall ${DESKTOP_PKG}" \
      back "Back"
    case "$step" in
      upgrade) install_nala_upgrade || true ;;
      ssh)
        SSH_PUBKEY=""; PERMIT_ROOT="no"; ROOT_PW=""; VM_PASSWORD=""
        ask_ssh_and_root
        configure_ssh || true ;;
      password)
        ask_password "New password for '${VM_USER}'"
        guest_run "Changing ${VM_USER}'s password" <<EOF || true
set -e
P=$(printf '%q' "$PASSWORD_RESULT")
echo "${VM_USER}:\$P" | chpasswd
EOF
        # GNOME Remote Desktop's RDP login uses sadmin's password too.
        if [[ "$RDP_KIND" == grd ]]; then
          guest_run "Updating the RDP password" <<EOF || true
set -e
P=$(printf '%q' "$PASSWORD_RESULT")
${GRD_SET_CREDENTIALS_FN}
grd_set_credentials ${VM_USER} "\$P"
EOF
        fi
        ;;
      xrdp)
        ask_rdp_options
        if [[ "$RDP_KIND" == grd ]]; then
          ask_password "${VM_USER}'s current password (used for RDP connections)"
          install_grd "$PASSWORD_RESULT" || msg_warn "GNOME Remote Desktop setup failed."
        else
          install_xrdp || msg_warn "xrdp install failed."
        fi ;;
      browsers) ask_snap_and_browsers; install_browsers ;;
      rdpcheck) check_rdp ;;
      lxqtfix)
        if [[ "$FLAVOR" == lubuntu ]]; then fix_lubuntu_xrdp_session || true
        else msg_warn "Only Lubuntu VMs need this."; fi ;;
      claude) run_claude_deployer || true ;;
      desktop) install_desktop || true ;;
      back) return 0 ;;
    esac
  done
}

modify_vm() {
  local choice v snaps snap name
  echo
  echo " VMs created by this script:"
  list_our_vms
  while true; do
    ask VMID "VM ID to modify" ""
    [[ -e "/etc/pve/qemu-server/${VMID}.conf" ]] && break
    echo " There is no VM ${VMID} on this node."
  done
  load_vm
  while true; do
    echo
    echo " ${BOLD}VM ${VMID} (${HN})${CL}: ${CORE_COUNT} cores, ${RAM_SIZE} MiB RAM, ${DISK_SIZE:-?} GiB disk, display ${DISPLAY_TYPE}, MAC ${MAC}, $(qm status "$VMID" | awk '{print $2}')"
    choose choice "What do you want to do?" 9 \
      ram "Change RAM" cores "Change CPU cores" mac "Change MAC address" \
      display "Change display" disk "Grow the disk" steps "Rerun setup steps" \
      rollback "Roll back to a snapshot" snapshot "Take a snapshot" finish "Done"
    case "$choice" in
      ram) select_ram; qm set "$VMID" --memory "$RAM_SIZE" >/dev/null; msg_ok "RAM set to ${RAM_SIZE} MiB"; pending_note ;;
      cores) ask_number CORE_COUNT "CPU cores" "$CORE_COUNT" 1; qm set "$VMID" --cores "$CORE_COUNT" >/dev/null; msg_ok "Cores set to ${CORE_COUNT}"; pending_note ;;
      mac)
        ask_mac "$VMID"
        qm set "$VMID" --net0 "$(sed -E "s/([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/${MAC}/" <<<"$NET0")" >/dev/null
        NET0="$(qm config "$VMID" | sed -n 's/^net0: //p')"
        msg_ok "net0 is now: ${NET0}"; pending_note ;;
      display)
        choose DISPLAY_TYPE "Display:" 1 virtio "VirtIO-GPU" std "Standard VGA" qxl "SPICE (qxl)"
        qm set "$VMID" --vga "$DISPLAY_TYPE" >/dev/null; msg_ok "Display set to ${DISPLAY_TYPE}"; pending_note ;;
      disk)
        ask_number v "New disk size in GiB (larger than ${DISK_SIZE:-current})" "$(( ${DISK_SIZE:-30} + 10 ))" $(( ${DISK_SIZE:-0} + 1 ))
        if qm disk resize "$VMID" scsi0 "${v}G" >/dev/null; then
          DISK_SIZE="$v"; msg_ok "Disk grown to ${v} GiB (the root partition grows on next boot)"
        else
          msg_error "Resize failed."
        fi ;;
      steps) rerun_steps ;;
      rollback)
        snaps="$(qm listsnapshot "$VMID" | sed -n 's/^[^A-Za-z0-9]*\([A-Za-z0-9_-]*\) .*/\1/p' | grep -v '^current$' || true)"
        if [[ -z "$snaps" ]]; then echo " VM ${VMID} has no snapshots."; continue; fi
        echo " Snapshots: $(echo "$snaps" | tr '\n' ' ')"
        ask snap "Snapshot to roll back to" "$(echo "$snaps" | tail -n1)"
        if ! grep -qx -- "$snap" <<<"$snaps"; then echo " No snapshot called ${snap}."; continue; fi
        if ask_yn "Roll VM ${VMID} back to '${snap}'? Changes made since then are lost." n; then
          if qm rollback "$VMID" "$snap"; then msg_ok "Rolled back to '${snap}'"; load_vm; fi
        fi ;;
      snapshot)
        ask name "Snapshot name" "manual-$(date +%Y%m%d-%H%M)"
        if qm snapshot "$VMID" "$name" --description "Taken with ubuntu-vm.sh on $(date '+%F %T')" >/dev/null; then
          msg_ok "Snapshot '${name}' created"
        else
          msg_error "Snapshot failed (names may use letters, digits, - and _ only)."
        fi ;;
      finish) break ;;
    esac
  done
  offer_upload
  echo "   Log file: ${LOG_FILE}"
}

# -----------------------------------------------------------------------------
# 10. Help and uninstall
# -----------------------------------------------------------------------------
show_help() {
  cat <<EOF

 ubuntu-vm.sh - build and manage Ubuntu, Lubuntu or Kubuntu ${UBUNTU_SERIES} desktop VMs on Proxmox VE 9

 Usage (as root on the Proxmox host):
   bash -c "\$(curl -fsSL ${SCRIPT_URL})"
   bash ubuntu-vm.sh [--help]

 Main menu:
   1) Create a new Ubuntu, Lubuntu or Kubuntu VM
        Fully unattended: Ubuntu ${UBUNTU_SERIES} cloud image + cloud-init, then
        ubuntu-desktop (GNOME), lubuntu-desktop (LXQt) or kubuntu-desktop (KDE Plasma),
        nala + upgrade, OpenSSH, guest agent, remote desktop (RDP: GNOME Remote
        Desktop on Ubuntu, xrdp on Lubuntu and Kubuntu) and
        (optionally) Firefox from Mozilla, no snap, Brave + Brave Origin.
        Ends with the snapshot '${SNAPSHOT_NAME}'.
   2) Modify an existing VM
        Change RAM, cores, MAC or display, grow the disk, rerun setup steps,
        roll back to a snapshot or take a new one.
   3) Uninstall
        Remove a VM created by this script (with its disks and snapshots),
        and/or the files this script leaves on the host.
   4) Help        this text
   5) Quit

 Answering prompts: the default is in [brackets]; press Enter to keep it.
 [y/N] means the default is no, [Y/n] means yes. Passwords are not shown.

 While it runs:
   * It runs inside tmux. If the shell closes: tmux attach -t ${TMUX_SESSION}
   * Ctrl+C stops it and offers to delete a VM created in this run.

 Files on the host:
   ${LOG_DIR}/                 logs and console screenshots (root only)
   ${IMAGE_CACHE_DIR}/${CLOUD_IMAGE_NAME}   cached cloud image
   ${GH_CONF_DIR}/                 saved defaults per flavor (no passwords) and
                                    optional GitHub upload settings (root only)

 Environment:
   UBUNTU_VM_NO_TMUX=1    do not start inside tmux (LUBUNTU_VM_NO_TMUX=1 also works)

 More: https://github.com/solchjg/ubuntu-proxmox-vm-install

EOF
}

# Remove a VM created by this script, with its disks, snapshots and its
# cloud-init snippet. Needs the VM ID typed twice.
uninstall_vm() {
  local id again tagged snapcount f
  echo
  echo " VMs created by this script:"
  list_our_vms
  ask id "VM ID to remove (blank = cancel)" ""
  [[ -n "$id" ]] || return 0
  if [[ ! -e "/etc/pve/qemu-server/${id}.conf" ]]; then
    echo " There is no VM ${id} on this node."; return 0
  fi
  tagged=no
  is_our_vm "$id" && tagged=yes
  if [[ "$tagged" == no ]]; then
    msg_warn "VM ${id} was not created by this script (no 'ubuntu-vm' or 'lubuntu' tag)."
    ask_yn "Remove it anyway?" n || return 0
  fi
  snapcount="$(qm listsnapshot "$id" 2>/dev/null | grep -vc 'current' || true)"
  echo
  echo " ${RD}This permanently deletes VM ${id} ($(sed -n 's/^name: //p' "/etc/pve/qemu-server/${id}.conf")),${CL}"
  echo " ${RD}all its disks and its ${snapcount} snapshot(s). It cannot be undone.${CL}"
  ask again "Type the VM ID again to confirm (blank = cancel)" ""
  if [[ "$again" != "$id" ]]; then
    echo " Not confirmed; nothing removed."; return 0
  fi
  msg_info "Stopping VM ${id}"
  qm stop "$id" >/dev/null 2>&1 || true
  msg_info "Destroying VM ${id}, its disks and snapshots"
  if qm destroy "$id" --purge 1 --destroy-unreferenced-disks 1 >/dev/null; then
    msg_ok "VM ${id} removed"
  else
    msg_error "Could not destroy VM ${id}; check the web UI."
    return 0
  fi
  for f in $(snippet_files "$id"); do
    [[ -e "$f" ]] && rm -f "$f" && msg_ok "Removed leftover snippet ${f}"
  done
  return 0
}

# Paths of this script's cloud-init snippets on all snippet storages.
#   snippet_files [VMID]   (blank = all)
snippet_files() {
  local st dir
  for st in $(pvesm status -content snippets 2>/dev/null | awk 'NR>1 {print $1}'); do
    dir="$(dirname "$(pvesm path "${st}:snippets/x.yaml" 2>/dev/null)")" || continue
    # shellcheck disable=SC2086  # ${1:-*} must glob when no VMID is given
    ls "${dir}"/ubuntu-vm-${1:-*}-user.yaml "${dir}"/lubuntu-vm-${1:-*}-user.yaml 2>/dev/null || true
  done
}

# Remove what the script leaves on the host, asking about each item.
uninstall_files() {
  local img="${IMAGE_CACHE_DIR}/${CLOUD_IMAGE_NAME}" snips content del_logs=no
  echo
  echo " Files this script created on the host:"
  if [[ -f "$img" ]]; then
    ask_yn "Delete the cached cloud image (${img}, $(du -h "$img" | cut -f1))?" y && rm -f "$img" && msg_ok "Deleted ${img}"
  fi
  snips="$(snippet_files)"
  if [[ -n "$snips" ]]; then
    echo "$snips" | sed 's/^/   /'
    ask_yn "Delete these leftover cloud-init snippets?" y && echo "$snips" | xargs rm -f && msg_ok "Deleted leftover snippets"
  fi
  if [[ -e "${GH_CONF_DIR}/snippets-enabled-on-local" ]]; then
    if ask_yn "This script enabled 'snippets' on the 'local' storage. Turn that off again?" y; then
      content="$(pvesh get /storage/local --output-format json | perl -MJSON -0777 -ne 'print join ",", grep { $_ ne "snippets" } split /,/, decode_json($_)->{content}')"
      pvesm set local --content "$content" && rm -f "${GH_CONF_DIR}/snippets-enabled-on-local" && msg_ok "Snippets turned off on 'local'"
    fi
  fi
  if compgen -G "${GH_CONF_DIR}/defaults-*" >/dev/null; then
    ask_yn "Delete the saved per-flavor defaults ($(cd "$GH_CONF_DIR" && echo defaults-*))?" y \
      && rm -f "${GH_CONF_DIR}"/defaults-* && msg_ok "Deleted saved defaults"
  fi
  if [[ -s "${GH_CONF_DIR}/token" ]]; then
    ask_yn "Delete the GitHub upload settings and token (${GH_CONF_DIR})?" y && rm -f "${GH_CONF_DIR}/token" "${GH_CONF_DIR}/repo" && msg_ok "Deleted upload settings"
  fi
  rmdir "$GH_CONF_DIR" 2>/dev/null || true
  if [[ -d "$OLD_LOG_DIR" ]]; then
    ask_yn "Delete the logs from before the rename in ${OLD_LOG_DIR}?" n && rm -rf "$OLD_LOG_DIR" && msg_ok "Deleted ${OLD_LOG_DIR}"
  fi
  if [[ -d "$LOG_DIR" ]]; then
    ask_yn "Delete all logs and screenshots in ${LOG_DIR} (including this run's)?" n && del_logs=yes
  fi
  echo "   tmux and Proxmox itself are left installed."
  if [[ "$del_logs" == yes ]]; then
    echo "   Deleting ${LOG_DIR} now; this run's log ends here."
    rm -rf "$LOG_DIR"
  fi
  return 0
}

uninstall_menu() {
  local what
  echo
  choose what "Uninstall what?" 4 \
    vm "A VM created by this script (disks and snapshots too)" \
    files "This script's files on the host (image cache, snippets, settings, logs)" \
    both "Both" \
    back "Back"
  case "$what" in
    vm) uninstall_vm ;;
    files) uninstall_files ;;
    both) uninstall_vm; uninstall_files ;;
    *) ;;
  esac
}

main() {
  case "${1:-}" in
    -h|--help) show_help; exit 0 ;;
    "") ;;
    *) echo " Unknown option: $1"; show_help; exit 1 ;;
  esac
  ensure_tmux
  header_info
  preflight
  migrate_old_names
  start_logging
  msg_ok "Logging to ${BL}${LOG_FILE}${CL}"

  local mode
  while true; do
    echo
    choose mode "What do you want to do?" 1 \
      new "Create a new Ubuntu, Lubuntu or Kubuntu VM" \
      modify "Modify an existing VM (rerun steps, hardware, snapshots)" \
      uninstall "Uninstall (remove a VM and/or this script's files)" \
      help "Help" \
      quit "Quit"
    case "$mode" in
      new) break ;;
      modify) modify_vm; return 0 ;;
      uninstall) uninstall_menu ;;
      help) show_help ;;
      quit) echo "   Log file: ${LOG_FILE}"; return 0 ;;
    esac
  done

  ensure_image
  ensure_snippet_storage

  echo
  choose FLAVOR "Desktop:" 1 lubuntu "Lubuntu (LXQt, light)" kubuntu "Kubuntu (KDE Plasma, about 2 GB more RAM in use)" \
    ubuntu "Ubuntu (GNOME, about 2 GB more RAM in use; RDP through GNOME Remote Desktop)"
  set_flavor "$FLAVOR"
  [[ "$HN" != "lubuntu" ]] || HN="$FLAVOR"
  load_defaults

  echo
  if [[ -n "$DEFAULTS_LOADED" ]]; then
    echo " Defaults: your last ${DESKTOP_NAME} VM's settings ($(date -r "$DEFAULTS_LOADED" '+%F')):"
  else
    echo " Default settings:"
  fi
  echo " ${MACHINE_TYPE}, $([[ "$BIOS" == ovmf ]] && echo UEFI || echo SeaBIOS), ${DISPLAY_TYPE} display, ${CORE_COUNT} CPU cores (${CPU_TYPE}), ${RAM_SIZE} MiB RAM,"
  echo " ${DISK_SIZE} GiB disk (cache ${DISK_CACHE}) on ${STORAGE}, bridge ${BRG}${VLAN}${MTU}, hostname ${HN}."
  echo " Default mode asks only for the VM ID, the RAM size and the MAC address."
  if ask_yn "Use these settings? (n = advanced settings)" "$([[ "$SETTINGS_MODE" == advanced ]] && echo n || echo y)"; then
    SETTINGS_MODE="default"
    default_settings
  else
    SETTINGS_MODE="advanced"
    advanced_settings
  fi
  post_install_settings

  header_info
  echo -e " ${BOLD}VM ${VMID}${CL}: ${HN}, ${MACHINE_TYPE}/${BIOS}, ${CORE_COUNT} cores (${CPU_TYPE}), ${RAM_SIZE} MiB RAM,"
  echo -e "        ${DISK_SIZE} GiB on ${STORAGE} (cache ${DISK_CACHE}), ${BRG} ${MAC}${VLAN}${MTU}"
  echo -e " Image: ${CLOUD_IMAGE_NAME} + ${DESKTOP_PKG}"
  echo -e " SSH:   key $([[ -n "$SSH_PUBKEY" ]] && echo yes || echo no), PermitRootLogin ${PERMIT_ROOT}"
  echo -e " Root:  password $([[ -n "$ROOT_PW" ]] && echo set || echo "not set")"
  if [[ "$RDP_KIND" == grd ]]; then
    echo -e " RDP:   GNOME Remote Desktop   Display: ${DISPLAY_TYPE}"
  else
    echo -e " xrdp:  flags '${XRDP_FLAGS:-none}'   Display: ${DISPLAY_TYPE}"
  fi
  echo -e " Apps:  Firefox from Mozilla ${FIREFOX_DEB}, remove snap ${REMOVE_SNAP}, Brave ${INSTALL_BRAVE},"
  echo -e "        KeePassXC ${INSTALL_KEEPASSXC}, RustConn ${INSTALL_RUSTCONN}, Claude Code deployer ${RUN_DEPLOYER}"
  # Repeated here: the earlier warnings scroll away before this screen.
  claude_needs_warnings
  echo

  save_defaults
  create_vm
  if [[ "$START_VM" != "yes" ]]; then
    msg_ok "VM created but not started (as requested). cloud-init runs when you start it;"
    echo "   the desktop, nala, SSH and remote desktop steps of this script are skipped."
    exit 0
  fi

  first_boot
  post_install
  finalize
  check_ssh
  shutdown_and_snapshot

  echo
  msg_ok "${GN}Done.${CL} ${DESKTOP_NAME} ${UBUNTU_SERIES} VM ${VMID} (${HN}) is ready, with snapshot '${SNAPSHOT_NAME}'."
  [[ -z "${VM_IP:-}" ]] || echo -e "   Start it, then connect with ${BL}ssh ${VM_USER}@${VM_IP}${CL} or RDP to ${BL}${VM_IP}:3389${CL}"
  if [[ "$PERMIT_ROOT" == "yes" ]]; then
    msg_warn "Reminder: PermitRootLogin yes is enabled. Keep this VM on a trusted network."
  fi
  if [[ "$RUN_DEPLOYER" == yes ]]; then
    VM_CREATED="no"   # the VM is finished: never offer to delete it from here on
    run_claude_deployer || msg_warn "The Claude Code deployer did not run. Rerun it with Modify > rerun setup steps."
  fi
  offer_upload
  echo "   Log file: ${LOG_FILE}"
}

main "$@"
