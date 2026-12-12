# SSH keys of the management terminal (WSL NixOS on desktop-1, tag:admin on the
# tailnet). Public keys only; no password is set anywhere. Only the generic nodes
# (nodes/_base) take these keys; kagoya-vps and home-desktop keep their own.
#
# desktop1-wsl-mldsa44: the owner's ML-DSA-44+Ed25519 key, standard type name
# `ssh-mldsa44-ed25519`, made in WSL with OpenSSH 10.6p2 (devShell) as
# ~/.ssh/id_mldsa44_ed25519 with a passphrase, loaded into a WSL ssh-agent only
# while it is used. SHA256:/PVtWF0sCqGiQQNDEbz+W4ek1DchWOBqd3dEfTlmwC8
#
# desktop1: C:\Users\chiba\.ssh\id_ed25519 in the Windows ssh-agent, used from WSL
# through bin/win-agent-bridge.sh (the bridge runs only while ssh runs). To be
# removed once the ML-DSA key is in use.
#
# The owner's Windows key id_mldsa44_ed25519 is not here: Win32-OpenSSH 10.4p1
# made it with the pre-standard type name `ssh-mldsa44-ed25519@openssh.com`,
# which OpenSSH 10.6p2 (this nixpkgs) rejects (nodes/README.md, "Management key").
{ ... }:
{
  users.users.operator.openssh = {
    authorizedKeys.keyFiles = [ ./admin-keys/desktop1-wsl-mldsa44.pub ];
    authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4uhy8T5GnGe+G53esadrdShscQvJruH+Gwa53WxCEm desktop1"
    ];
  };
}
