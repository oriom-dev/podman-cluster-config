# Trusted script, SMTP DATA stage, unauthenticated sessions only (session.data.script).
#
# Works out the address the mail was really sent to and its category, and records
# them in two headers that the user script (oriom-categories.sieve) and the webmail
# rely on:
#   X-Oriom-Original-To: shop.amazon@oriom.dev
#   X-Oriom-Category:    shop
#
# The address is the envelope recipient (the MX of oriom.dev is this server). With
# more than one envelope recipient the message is stored once, so no single address
# applies: it gets no address and no category (-> Unregistered).
#
# Category: the local part up to the first `+` or `.` (owner's decision; addresses
# using other characters get no category and stay unregistered). Lower case, [a-z0-9].
# X-Oriom-* headers sent by anyone else are removed first.

require ["envelope", "variables", "editheader", "regex", "relational",
         "comparator-i;ascii-numeric"];

deleteheader "X-Oriom-Original-To";
deleteheader "X-Oriom-Category";
# Used by the earlier Cloudflare Worker path; no longer read, never kept.
deleteheader "X-Oriom-Envelope-To";

set "orig" "";
if envelope :count "eq" :comparator "i;ascii-numeric" "to" "1" {
  if envelope :matches "to" "*" {
    set :lower "orig" "${1}";
  }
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
