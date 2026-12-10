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
# - unregistered or no category, and mail without X-Oriom-Original-To (forged
#   X-Oriom-Envelope-To, or an address the ingest script does not accept)
#                                        -> 未登録 (created when missing), never Inbox
# Every categorised message gets the keyword $cat_<category>, so the webmail can group
# the unregistered ones and move them when a category is registered.

require ["fileinto", "mailbox", "variables", "imap4flags", "spamtest",
         "relational", "comparator-i;ascii-numeric", "special-use"];

if spamtest :value "eq" :comparator "i;ascii-numeric" "10" {
  fileinto :specialuse "\\Junk" "Junk Mail";
  stop;
}

if allof (exists "X-Oriom-Original-To",
          header :matches "X-Oriom-Category" "*") {
  set "cat" "${1}";
  addflag "$cat_${cat}";
  if mailboxexists "Categories/${cat}" {
    keep;
    fileinto "Categories/${cat}";
    stop;
  }
}

fileinto :create "未登録";
