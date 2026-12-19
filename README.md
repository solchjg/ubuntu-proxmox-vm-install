# ubuntu-vm.sh

Builds an Ubuntu, Lubuntu or Kubuntu 26.04 desktop VM on Proxmox VE 9 with no manual steps. The script starts from the official Ubuntu 26.04 cloud image and uses cloud-init to create the user. It then adds the desktop and the rest of the setup through the QEMU guest agent, so there's no installer to click through and nothing is typed into the VM console.

## Usage

Run as root on the Proxmox host:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/solchjg/ubuntu-proxmox-vm-install/main/ubuntu-vm.sh)"
```

This repository and script used to be `lubuntu-proxmox-vm-install` and
`lubuntu-vm.sh`. GitHub redirects the old repository address, and
`lubuntu-vm.sh` is now a small stub that starts `ubuntu-vm.sh`, so old commands
keep working. VMs made by the old script are still recognised, and its
settings and logs are moved to the new names (`/root/.config/ubuntu-vm/`,
`/var/log/ubuntu-vm/`) on the first run.

The script restarts itself inside a `tmux` session (it offers to install tmux if it's missing). It shows how to reattach and waits 30 seconds, or until you press Enter, so you can read it. If you close the Proxmox shell, the script keeps running, and you can reattach with:

```bash
tmux attach -t ubuntu-vm
```

## Menu and help

The script starts with a menu: **Create a new Ubuntu, Lubuntu or Kubuntu VM**, **Modify an existing VM**, **Uninstall**, **Help** and **Quit**. `bash ubuntu-vm.sh --help` prints the same help without starting anything.

## What happens

1. **Checks.** Confirms it runs as root on Proxmox VE 9 and that the needed tools exist.
2. **Cloud image.** Downloads `ubuntu-26.04-server-cloudimg-amd64.img` into `/var/lib/vz/template/cache/` and verifies its SHA256. A cached copy is reused if it still matches the newest release; otherwise it is replaced.
3. **Snippets storage.** cloud-init reads its config from a storage with the *snippets* content type. If no storage has it, the script offers to enable snippets on `local`.
4. **Settings.** Plain terminal prompts: the default is shown in brackets and Enter keeps it. The first question is whether to create a new VM or modify an existing one (see below). For a new VM, first choose the desktop, **Lubuntu** (LXQt, the default), **Kubuntu** (KDE Plasma, about 2 GB more RAM in use) or **Ubuntu** (GNOME, about 2 GB more RAM in use), then *default* or *advanced*.
   - Defaults: q35, UEFI, VirtIO-GPU display, CPU type `host`, 40 GiB disk on `local-lvm`, cache none, 2 cores, `vmbr0`, and RAM picked from 4/8/12/16 GB or custom (8 GB preselected). Default mode asks for the VM ID (the next free one is preselected; type another to use it), the RAM size and whether to use a preset MAC address. After the first VM of a flavor, the defaults are that flavor's last settings (see [Saved defaults](#saved-defaults)).
   - Advanced: VM ID, machine type, firmware, disk size, cache, storage, hostname, CPU model, cores, RAM, bridge, MAC, VLAN, MTU, display (VirtIO-GPU, Standard VGA or SPICE), keyboard, verbose mode and start VM.
   - Then: the password for `sadmin`, an optional SSH public key (a file path or the pasted key), optional `PermitRootLogin yes` (with a security warning), an optional root password (asked twice, and it must be different from sadmin's), xrdp options on Lubuntu and Kubuntu (sound redirection `-s`, off by default; custom login screen `-l`), and separate choices, all off by default: remove snap completely, replace only the Firefox snap, install Brave, install KeePassXC and install RustConn.
5. **Create and first boot.** Imports the cloud image as the VM disk, grows it to the chosen size and attaches a cloud-init drive. On first boot, cloud-init creates `sadmin` and installs `qemu-guest-agent` and `openssh-server`. The script prints a status line every 30 seconds until the guest agent answers, usually within 2 to 5 minutes. If nothing has happened after 15 minutes, it saves a screenshot and asks whether to keep waiting.
6. **Post-install** (through `qm guest exec`, as root in the guest). Each step shows a live line with the elapsed time and the latest line of the guest's log, so you can see it's still working, plus its total time when it finishes:
   - install `ubuntu-desktop`, `lubuntu-desktop` or `kubuntu-desktop` (the same package set the ISO installs, about 1 to 3 GB of downloads) and make the graphical login the default. Kubuntu 26.04 logs in to Wayland only, so the Kubuntu flavor also installs `plasma-session-x11`, the X11 session xrdp needs
   - install nala, then `nala upgrade -y`
   - OpenSSH: upload the key to sadmin (and to root if root login is on), add `PermitRootLogin yes` in `/etc/ssh/sshd_config.d/10-permit-root-login.conf` if you chose it, and set the root password if you gave one
   - remote desktop (RDP, port 3389). If this step fails, the script warns you and carries on.
     - Lubuntu and Kubuntu: download the newest `xrdp-installer-X.Y.zip` from c-nergy.be (1.6 is the fallback) and run it as sadmin. sadmin gets passwordless sudo only for this step, and it is removed afterwards.
     - Lubuntu only: add `/etc/X11/Xsession.d/59ubuntu-vm-xrdp-lubuntu`, which sets `DESKTOP_SESSION=Lubuntu` in xrdp sessions. xrdp doesn't set it, and without it the session misses Lubuntu's settings in `/etc/xdg/xdg-Lubuntu`: the desktop icons are blank and the panel is LXQt's stock one. Console logins are unchanged.
     - Ubuntu: GNOME Remote Desktop in *remote login* mode (see [Ubuntu and remote desktop](#ubuntu-and-remote-desktop)). Ubuntu 26.04's GNOME runs on Wayland only, with no X11 session left for xrdp.
   - only if you chose it: replace the Firefox snap with Firefox from Mozilla's APT repository (`packages.mozilla.org`, pinned to priority 1000). An APT pin blocks Ubuntu's snap-installing `firefox` package from coming back.
   - only if you chose it: **remove snap completely.** Every snap is removed (in rounds, apps before the runtimes and bases they use), then snapd is stopped and purged, leftover snap mounts are unmounted, and `/snap`, `/var/snap`, `/var/lib/snapd`, `/var/cache/snapd` and each user's `~/snap` are deleted. An APT pin keeps snapd from coming back (`ubuntu-desktop` recommends it). On Ubuntu this also removes the App Center and the firmware updater. Choosing this also replaces Firefox as above, so there is still a browser.
   - only if you chose it: install Brave (`curl -fsS https://dl.brave.com/install.sh | sh`) and Brave Origin (the same script with `FLAVOR=origin`)
   - only if you chose it: install [KeePassXC](https://keepassxc.org/) from the Ubuntu archive (`apt install keepassxc`)
   - only if you chose it: install [RustConn](https://github.com/totoshko88/RustConn), a GTK connection manager for SSH, RDP, VNC and more. It comes from the author's openSUSE Build Service APT repository for this Ubuntu release (`download.opensuse.org/repositories/home:/totoshko88:/rustconn/xUbuntu_26.04`), as RustConn's install guide gives it, with the key in `/etc/apt/keyrings/rustconn.gpg`. The deb is used rather than the Flatpak, which has been reported to fail on RDP connections inside its sandbox.
   - if the browser, snap or app steps fail, the script warns you and carries on
7. **Finalize.** Disables cloud-init, switches networking to NetworkManager (as on a normal desktop install), removes the cloud-init drive and the config snippet, reboots once and checks that the graphical login (SDDM, or GDM on Ubuntu) is running and SSH answers.
8. **Snapshot.** Shuts the VM down and takes the snapshot `initial-install`.
9. **Claude Code deployer** (only if you chose it). Starts the VM again and runs the Claude Code deployer in it, over SSH in the same window (see [Claude Code](#claude-code)). Then it offers the snapshot `claude-code`.

## Ubuntu and remote desktop

On Ubuntu the script sets up GNOME's own RDP server, GNOME Remote Desktop, in
*remote login* mode. It answers on port 3389 even when no one is logged in:

1. Connect with an RDP client (Remmina, FreeRDP, Microsoft Remote Desktop) to
   the VM's address and accept its self-signed certificate.
2. Enter `sadmin` and sadmin's password. These are the RDP credentials.
3. The Ubuntu login screen appears: log in as sadmin again.

The script also skips GNOME's first-login wizard for sadmin and turns off
automatic suspend, which would otherwise stop the VM from answering RDP and
the guest agent after some idle time. Changing sadmin's password in **Modify**
updates the RDP password too.

There are reports of Windows' built-in client (`mstsc`) failing to connect to
GNOME Remote Desktop's remote login on recent Ubuntu releases. If it fails for
you, use Remmina or FreeRDP.

If a client can't connect:

- After the remote desktop step, and again after the reboot, the script checks
  that something listens on port 3389 and warns if not.
- Run **Modify > rerun setup steps > Remote desktop diagnostics**. It prints
  the service state, the port, the firewall and the service's log, and the
  output goes to the script's log.
- If the service log says *Credentials are not set, denying client*, the RDP
  credentials are missing: run **Set up remote desktop again** in Modify, or
  in the VM run `sudo grdctl --system rdp set-credentials sadmin` (it asks
  for the password) and `sudo systemctl restart gnome-remote-desktop`.
- Remote login only works while no one is logged in to the VM's desktop at
  the console: log out there first. The diagnostics list such sessions.
- After you log in at the login screen, GNOME hands the connection over to
  your session with an RDP *server redirection*; the client has to follow it
  and reconnect. In Remmina, leave the security protocol on *Automatic
  negotiation*.

## Saved defaults

The script remembers your answers separately for each flavor (Ubuntu, Lubuntu
and Kubuntu). The next time you create a VM of that flavor, they are the
defaults: the summary before *default or advanced* shows them, and every
prompt in advanced mode offers them in brackets. The setting you chose last
time, default or advanced mode, is preselected too.

Saved: machine type, firmware, disk size, cache and storage, hostname, CPU
model and cores, RAM, bridge, VLAN, MTU, display, keyboard, verbose mode,
start VM, the SSH key answer (the file path or the public key), whether to run the Claude Code deployer, the xrdp
options, and the Firefox, snap, Brave, KeePassXC and RustConn choices.

Never saved: passwords, the VM ID, the MAC address, `PermitRootLogin` and the
root password choice.

The files are `/root/.config/ubuntu-vm/defaults-<flavor>` (mode 600). They
are written once you confirm the summary, just before the VM is created.
Delete one to go back to the built-in defaults, or remove them all with
**Uninstall > this script's files**.

## Preset MAC address

If you choose a preset MAC, the script checks that it is a valid unicast address (`AA:BB:CC:DD:EE:FF`, dashes are accepted). It refuses one that another VM or container in the cluster already uses, and warns and asks again if the address is currently active on your network.

## Modifying an existing VM

Run the script again and choose **Modify an existing VM**. It lists the VMs it created (tagged `ubuntu-vm` plus the flavor: `ubuntu`, `lubuntu` or `kubuntu`; VMs from before the rename are tagged `lubuntu`, plus `kubuntu` for Kubuntu) and lets you:

- change RAM, CPU cores, MAC address (same checks as above) or display. If the VM is running, the change applies after its next full stop and start.
- grow the disk. It can't shrink, and the root partition grows on the next boot.
- rerun setup steps through the guest agent: `nala upgrade`, SSH options and root password, change sadmin's password, set up remote desktop again, the Firefox, snap removal, Brave, KeePassXC and RustConn choices (asked again one by one), on Lubuntu the fix for xrdp sessions with blank desktop icons, running the Claude Code deployer, remote desktop diagnostics (service state, whether port 3389 is listening, firewall and the service's recent log; it never shows the RDP password), or reinstall the VM's desktop package. The VM is started if needed.
- roll back to a snapshot (asks for confirmation) or take a new one.

The modify mode never offers to delete the VM.

## Uninstall

Choose **Uninstall** in the menu to remove:

- **a VM created by this script**, with its disks, all its snapshots and any leftover cloud-init snippet. It lists the VMs it created, warns if you pick one without its tags, and only deletes after you type the VM ID a second time.
- **this script's files on the host**, asking about each item: the cached cloud image, leftover snippets, the *snippets* content type on `local` (only if the script turned it on), the GitHub upload settings, and the logs and screenshots in `/var/log/ubuntu-vm/` (default no).

tmux stays installed.

## Uploading logs to GitHub

At the end of a run, and on abort, the script can upload the log and that run's screenshots to a **private** GitHub repository, so they can be read without attaching them by hand. Files go to `runs/<log name>/`.

One-time setup:

1. On GitHub, create a private repository, for example `ubuntu-vm-logs`.
2. Create a fine-grained personal access token limited to that repository, with **Contents: Read and write**.
3. Answer yes when the script offers the upload and enter the repository and token. The script confirms that the repository is private before it saves anything. Settings are stored in `/root/.config/ubuntu-vm/` (mode 700). The token never appears on a command line.

## Aborting

Ctrl+C, or answering *n* when asked to keep waiting, asks `Delete VM <id> and all its disks? [y/N]`. Answering yes stops the VM and runs `qm destroy --purge --destroy-unreferenced-disks`. The cached cloud image and the log are kept.

## Security notes

- The cloud-init snippet contains only a SHA-512 hash of the sadmin password. It's mode 600 and is deleted once the VM is set up.
- The root password is set inside the guest through the guest agent's stdin, so it never appears on a command line or in a file on the host.
- **Logs.** Everything shown on screen is logged on the host to `/var/log/ubuntu-vm/ubuntu-vm-<date>.log`. The directory is mode 700 and the files are 600. Prompts are logged but your answers aren't, passwords are typed with echo off, and the script never prints a password, so no password reaches the log. Commands run inside the guest are logged to `/var/log/ubuntu-vm-setup.log` in the VM.
- `PermitRootLogin yes` exposes root to brute-force attempts. Only use it on a trusted network, and prefer key login.

## Notes

- The VM needs internet access (DHCP) on the chosen bridge.
- The c-nergy installer officially lists standard Ubuntu 22.04 to 25.x. It may complain about Lubuntu, Kubuntu or 26.04, which is why the xrdp step does not stop the script when it fails.
- The RDP password for GNOME Remote Desktop (Ubuntu) is passed to `grdctl` on its stdin, inside the guest. The script then checks that the credentials were really stored; where the stdin form stores nothing (seen on Ubuntu 26.04, where every client then got "Credentials are not set"), it passes them as `grdctl` arguments instead, so for that moment they are visible in the guest's process list.
- If you choose not to start the VM, cloud-init still runs when you start it later, but the desktop, nala, SSH and remote desktop steps are skipped.

## Claude Code

The script can turn the new VM into a Claude Code development box with the
deployer from [`solchjg/claude-code-install-scripts`](https://github.com/solchjg/claude-code-install-scripts)
(`Claude_Code_Lubuntu_Deployer.sh`, which also runs on Ubuntu and Kubuntu). It
installs Claude Code, Claude Desktop with Cowork, and the dev tools.

- **When creating a VM**, answer yes to *Run the Claude Code deployer in the
  VM when it's ready?*

The defaults suit Claude Code: CPU type `host`, because Cowork (in Claude
Desktop) runs its own small VM and needs nested virtualization, and a 40 GB
disk. If you pick another CPU type, less than 40 GB of disk or less than 8 GB
of RAM, the script warns you, both after the settings and again on the final
summary screen; these only matter if you install Claude Code in the VM. If you
choose to run the deployer, it offers to switch to CPU type `host`, a 40 GiB
disk and 8 GB of RAM where the settings fall short. CPU type `host` ties the VM to this host's CPU model, so
live migration to a node with a different CPU won't work; choose
`x86-64-v2-AES` if you need that and don't need Cowork.
- **For an existing VM**, choose **Modify > rerun setup steps > Run the Claude
  Code deployer**.

The deployer asks its own questions (hostname, the Claude user, passwords),
so the script runs it over SSH with a terminal, in the same window:

1. The guest agent clones (or updates) the deployer into
   `~sadmin/claude-code-install-scripts`.
2. The script connects with `ssh -t sadmin@<VM address>` and runs
   `sudo bash ~/claude-code-install-scripts/Claude_Code_Lubuntu_Deployer.sh`.
   Enter sadmin's password if SSH asks (no key), and again for sudo.
3. When the deployer ends, the script offers to shut the VM down and take the
   snapshot `claude-code` (with a date added if that name is taken).

The VM's SSH host key is kept in `/root/.config/ubuntu-vm/known_hosts`, so
root's own `known_hosts` is left alone. Answers you type with echo off (the
passwords) are not shown and so never reach the script's log; the rest of the
deployer's output is logged like everything else.
