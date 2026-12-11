# A copy to the owner's Gmail (services.oriom-mail.gmailCopy). Inserted into
# oriom-categories.sieve after the spam check, so spam is never copied.
#
# The address is read by Stalwart when it loads its configuration (the macro below,
# the mail-copy-to secret); it is not in this repository or the Nix store. Stalwart
# has no SRS: the copy is sent with the account's own address as the envelope
# sender, so SPF passes at Gmail and a bounce returns to the account, not to the
# original sender. Gmail's DMARC check then relies on the original DKIM signature.
set "copyto" "@COPY_TO@";
if string :regex "${copyto}" "^[[:space:]]*([^[:space:]@]+@[^[:space:]@]+)[[:space:]]*$" {
  redirect :copy "${1}";
}
