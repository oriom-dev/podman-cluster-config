# SSH key exchange: post-quantum hybrids only, on every host (sshd and the system
# ssh client).
#
#   mlkem768x25519-sha256               ML-KEM-768 + X25519 (OpenSSH >= 9.9; default
#                                       since 10.0; Win32-OpenSSH 10.4p1, gitlab.com,
#                                       github.com)
#   sntrup761x25519-sha512              Streamlined NTRU Prime + X25519, standard
#                                       name (OpenSSH >= 9.9)
#   sntrup761x25519-sha512@openssh.com  the same algorithm under its older name
#                                       (OpenSSH 8.5-9.8)
#
# A client that offers only classical exchanges (curve25519, ECDH, DH) is refused
# with "no matching key exchange method found": OpenSSH older than 8.5, PuTTY older
# than 0.78, most libssh/paramiko/JSch versions, and Windows' bundled
# C:\Windows\System32\OpenSSH\ssh.exe 9.5p2 (its LibreSSL build has neither sntrup761
# nor ML-KEM). Win32-OpenSSH 10.4p1 from C:\Program Files\OpenSSH connects with
# ML-KEM. tests/ssh.nix checks both sides.
#
# Signatures are not forced here. NixOS's default host keys (services.openssh.hostKeys)
# include an ML-DSA-44 + Ed25519 key (ssh-mldsa44-ed25519, OpenSSH 10.6p2) next to the
# RSA and Ed25519 ones; nodes/_base/identity.nix makes the same pair. Clients use it
# once it is pinned in nodes/known_hosts (OpenSSH prefers the key types it already
# knows for a host, so pinning the new key moves a client, and nothing else does).
# User keys stay as they are. Classical signatures are not exposed to
# harvest-now-decrypt-later, so they can move after the key exchange.
{ ... }:
let
  kex = [
    "mlkem768x25519-sha256"
    "sntrup761x25519-sha512"
    "sntrup761x25519-sha512@openssh.com"
  ];
in
{
  services.openssh.settings.KexAlgorithms = kex;
  programs.ssh.kexAlgorithms = kex;
}
