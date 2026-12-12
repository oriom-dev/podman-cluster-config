# Stalwart 1.x: trusted script, SMTP DATA stage, unauthenticated sessions only
# (MtaStageData.script). The 0.15 version is ../oriom-ingest.sieve.
#
# 1.x has already replaced the envelope recipient by the account's own address here
# (catch-all and sub-addresses), so the address the mail was sent to cannot be read at
# this stage. Stalwart records it at delivery, as the first X-Original-To header; the
# user script (oriom-categories.sieve) reads it there. This script only:
# - removes X-Oriom-* headers and any X-Original-To sent by anyone else, so that the
#   only X-Original-To at delivery is Stalwart's;
# - marks mail with exactly one envelope recipient (X-Oriom-Single). With more than
#   one the message is stored once, so no single address applies: no address and no
#   category (-> Unregistered), as with 0.15.

require ["envelope", "editheader", "relational", "comparator-i;ascii-numeric"];

deleteheader "X-Oriom-Original-To";
deleteheader "X-Oriom-Category";
deleteheader "X-Oriom-Single";
deleteheader "X-Oriom-Envelope-To";
deleteheader "X-Original-To";

if envelope :count "eq" :comparator "i;ascii-numeric" "to" "1" {
  addheader "X-Oriom-Single" "1";
}
