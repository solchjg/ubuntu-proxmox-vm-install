# CLAUDE.md

`ubuntu-vm.sh` builds an Ubuntu, Lubuntu or Kubuntu 26.04 desktop VM on Proxmox VE 9 without manual steps. `README.md` is its manual, including every step it takes.

## Rules

- It stays a single file: users run it straight from `main` with `curl`, so **a merge to `main` is a release**.
- `lubuntu-vm.sh` is a stub that keeps old commands working. Keep it, and keep recognising the VMs, settings and logs of the old name.
- It runs as root on a Proxmox host. Never run it on a real host without the user's yes.
- Passwords and the GitHub token never appear on a command line or in a log.
- The optional Claude Code step clones `solchjg/claude-code-install-scripts` and runs its Lubuntu deployer by name: a rename there breaks it here.
- When a prompt, default or step changes, update the README and the script's `--help` in the same change.
- This repository is public: example addresses only.

## Checks

There is no CI.

```bash
bash -n ubuntu-vm.sh && bash -n lubuntu-vm.sh
shellcheck ubuntu-vm.sh lubuntu-vm.sh
```

`shellcheck` has a few existing warnings; add no new ones. A real run needs a Proxmox VE 9 host.
