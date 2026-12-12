# SSH keys of the management terminal (WSL NixOS on desktop-1, tag:admin on the
# tailnet). Public keys only; no password is set anywhere.
#
# desktop1: C:\Users\chiba\.ssh\id_ed25519 in the Windows ssh-agent, used from WSL
# through bin/win-agent-bridge.sh (the bridge runs only while ssh runs).
#
# Not here yet: the owner's post-quantum key id_mldsa44_ed25519. Win32-OpenSSH
# 10.4p1 made it with the pre-standard type name `ssh-mldsa44-ed25519@openssh.com`;
# OpenSSH 10.6p2 (this nixpkgs) only knows `ssh-mldsa44-ed25519` and rejects the
# key ("not a public key file"). A key made with `ssh-keygen -t mldsa44-ed25519` from
# OpenSSH >= 10.6 works (tests/node-identity.nix logs in with one); see
# nodes/README.md ("Management key") for the options.
{ ... }:
{
  users.users.operator.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4uhy8T5GnGe+G53esadrdShscQvJruH+Gwa53WxCEm desktop1"
  ];
}
