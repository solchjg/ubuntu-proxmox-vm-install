#!/usr/bin/env bash
# lubuntu-vm.sh was renamed to ubuntu-vm.sh when the script learned to build
# plain Ubuntu (GNOME) VMs as well as Lubuntu and Kubuntu. This stub keeps old
# commands working: it starts ubuntu-vm.sh with the same arguments.
set -euo pipefail
echo " lubuntu-vm.sh is now ubuntu-vm.sh (Ubuntu, Lubuntu and Kubuntu VMs). Starting it..."
if [[ -n "${BASH_SOURCE[0]:-}" && -f "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/ubuntu-vm.sh" ]]; then
  exec bash "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/ubuntu-vm.sh" "$@"
fi
exec bash -c "$(curl -fsSL https://raw.githubusercontent.com/solchjg/ubuntu-proxmox-vm-install/main/ubuntu-vm.sh)" ubuntu-vm.sh "$@"
