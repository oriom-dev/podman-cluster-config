# shellcheck shell=bash
# The post-quantum SSH key exchanges, the same list as modules/ssh.nix, for the ssh
# of the bin/ scripts: against a host that offers none of them, ssh fails instead of
# falling back to a classical exchange. One word, so it also fits NIX_SSHOPTS.
# shellcheck disable=SC2034
SSH_KEX_OPTION=-oKexAlgorithms=mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com
