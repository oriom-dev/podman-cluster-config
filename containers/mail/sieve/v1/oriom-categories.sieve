# Stalwart 1.x: global user script (SieveUserScript oriom-categories). The account's
# active script includes it:
#
#   require ["include"];
#   include :global "oriom-categories";
#
# The 0.15 version is ../oriom-categories.sieve; the filing is the same. Here the
# address and the category are worked out at delivery (see v1/oriom-ingest.sieve):
# the address the mail was sent to is Stalwart's own X-Original-To (the first one;
# the ingest script removed any the sender added), or the envelope recipient when
# Stalwart added none (mail to the account's own address). Only mail marked
# X-Oriom-Single by the ingest script gets one. The script records them as before:
#   X-Oriom-Original-To: shop.amazon@oriom.dev
#   X-Oriom-Category:    shop
# Category: the local part up to the first `+` or `.`, [a-z0-9] only.
#
# Filing:
# - spam (Stalwart's verdict)            -> Junk only
# - registered category (Categories/<category> exists)
#                                        -> Inbox and Categories/<category> (one
#                                           message in both mailboxes)
# - unregistered category               -> Unregistered/<category> (created)
# - no category                          -> Unregistered (created)
# Every categorised message gets the keyword $cat_<category>.
#
# With services.oriom-mail.gmailCopy.enable, every message that is not spam is also
# redirected to the owner's Gmail (sieve/gmail-copy.sieve replaces the marker below).

require ["fileinto", "mailbox", "variables", "imap4flags", "spamtest",
         "relational", "comparator-i;ascii-numeric", "special-use",
         "copy", "regex", "editheader", "index", "envelope"];

set "orig" "";
if exists "X-Oriom-Single" {
  if header :index 1 :matches "X-Original-To" "*" {
    set :lower "orig" "${1}";
  } elsif envelope :matches "to" "*" {
    set :lower "orig" "${1}";
  }
}
deleteheader "X-Oriom-Single";
deleteheader "X-Oriom-Original-To";
deleteheader "X-Oriom-Category";

# Only a plain address at oriom.dev is kept.
if not string :regex "${orig}" "^[a-z0-9._+=-]+@oriom\.dev$" {
  set "orig" "";
}
set "cat" "";
if not string :is "${orig}" "" {
  addheader "X-Oriom-Original-To" "${orig}";
  if string :regex "${orig}" "^([a-z0-9]+)([+.][^@]*)?@oriom\.dev$" {
    set "cat" "${1}";
    addheader "X-Oriom-Category" "${cat}";
  }
}

if spamtest :value "eq" :comparator "i;ascii-numeric" "10" {
  fileinto :specialuse "\Junk" "Junk Mail";
  stop;
}

# @gmail-copy@

if not string :is "${cat}" "" {
  addflag "$cat_${cat}";
  if mailboxexists "Categories/${cat}" {
    keep;
    fileinto "Categories/${cat}";
    stop;
  }
  fileinto :create "Unregistered/${cat}";
  stop;
}

fileinto :create "Unregistered";
