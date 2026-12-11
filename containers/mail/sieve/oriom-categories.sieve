# Global user script (sieve.untrusted.scripts.oriom-categories). The account's
# active script includes it:
#
#   require ["include"];
#   include :global "oriom-categories";
#
# Files mail by the X-Oriom-Category header that oriom-ingest.sieve set at the SMTP
# stage (that script removes copies sent by anyone else):
# - spam (Stalwart's verdict)            -> Junk only
# - registered category (the mailbox Categories/<category> exists)
#                                        -> Inbox and Categories/<category>, the same
#                                           message in both mailboxes (not a copy)
# - unregistered category               -> Unregistered/<category> (created when
#                                           missing), never Inbox
# - no category, and mail without X-Oriom-Original-To (several envelope recipients,
#   or an address the ingest script does not accept)
#                                        -> Unregistered (created when missing)
# Every categorised message gets the keyword $cat_<category>, so the webmail can group
# the unregistered ones and move them when a category is registered. Mailbox names
# are English only (owner's rule).
#
# With services.oriom-mail.gmailCopy.enable, every message that is not spam is also
# redirected to the owner's Gmail (sieve/gmail-copy.sieve replaces the marker below).

require ["fileinto", "mailbox", "variables", "imap4flags", "spamtest",
         "relational", "comparator-i;ascii-numeric", "special-use",
         "copy", "regex"];

if spamtest :value "eq" :comparator "i;ascii-numeric" "10" {
  fileinto :specialuse "\\Junk" "Junk Mail";
  stop;
}

# @gmail-copy@

if allof (exists "X-Oriom-Original-To",
          header :matches "X-Oriom-Category" "*") {
  set "cat" "${1}";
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
