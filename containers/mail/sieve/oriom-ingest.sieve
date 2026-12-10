# Trusted script, SMTP DATA stage, unauthenticated sessions only (session.data.script).
#
# Works out the address the mail was really sent to and its category, and records
# them in two headers that the user script (oriom-categories.sieve) and the webmail
# rely on:
#   X-Oriom-Original-To: shop.amazon@oriom.dev
#   X-Oriom-Category:    shop
#
# Where the original address comes from:
# - Stage 1.5 (MX at Cloudflare): the Email Worker forwards to a secret address at
#   in.oriom.dev (the only address accepted there) and adds X-Oriom-Envelope-To with
#   message.to. The header is trusted only when exactly one is present: the Worker
#   always adds one, so a copy forged by the sender makes two.
# - Stage 2 (MX here): the envelope recipient.
#
# Category: the local part up to the first `+` or `.` (owner's decision; addresses
# using other characters get no category and stay unregistered). Lower case, [a-z0-9].
# Headers of these names sent by anyone else are removed first.

require ["envelope", "variables", "editheader", "regex", "relational",
         "comparator-i;ascii-numeric"];

deleteheader "X-Oriom-Original-To";
deleteheader "X-Oriom-Category";

set "orig" "";
if envelope :domain :is "to" "in.oriom.dev" {
  if header :count "eq" :comparator "i;ascii-numeric" "X-Oriom-Envelope-To" "1" {
    if header :matches "X-Oriom-Envelope-To" "*" {
      set :lower "orig" "${1}";
    }
  }
} elsif envelope :matches "to" "*" {
  set :lower "orig" "${1}";
}

# Only a plain address at oriom.dev is kept.
if not string :regex "${orig}" "^[a-z0-9._+=-]+@oriom\\.dev$" {
  set "orig" "";
}

if not string :is "${orig}" "" {
  addheader "X-Oriom-Original-To" "${orig}";
  if string :regex "${orig}" "^([a-z0-9]+)([+.][^@]*)?@oriom\\.dev$" {
    addheader "X-Oriom-Category" "${1}";
  }
}
