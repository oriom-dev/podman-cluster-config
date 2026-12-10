# Trusted script, SMTP DATA stage, authenticated sessions only (session.data.script).
#
# Stalwart already requires MAIL FROM to be one of the account's addresses
# (session.auth.must-match-sender). This adds the same rule for the From header:
# exactly one From address, equal to the envelope sender. Anything else is refused
# with 5xx before it is queued.

require ["envelope", "variables", "relational", "comparator-i;ascii-numeric", "reject"];

set "mf" "";
if envelope :all :matches "from" "*" {
  set :lower "mf" "${1}";
}

if anyof (string :is "${mf}" "",
          not address :all :count "eq" :comparator "i;ascii-numeric" "from" "1",
          not address :all :is :comparator "i;ascii-casemap" "from" "${mf}") {
  reject "From must be the authenticated sender address";
}
