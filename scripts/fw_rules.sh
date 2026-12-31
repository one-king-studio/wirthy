#!/bin/sh
# fw_rules.sh — write a firewall rule set for the benchmark.
#
# Usage: scripts/fw_rules.sh <root> <arm>
#
# The rules live where TFirewall looks for them: one file per rule at
# <root>/firewall/rules/<id>.rule, the id matching the filename (a mismatch is
# refused at load, which is why the id is written into the file and not just
# the name). The text form is the firewall's own (FirewallRuleToText), so a
# fixture that is wrong fails the LOAD and the server logs why — it is not a
# silent no-op.
#
# THE ARMS ARE THE MEASUREMENT. A rule set costs two different things and a
# single number would hide which one a deployment pays:
#
#   scan    10 rules that MATCH NOTHING on /health — the walk itself
#   gate    1 rule that gates /health — the walk plus the action
#   none    no rules at all — the chain is armed but the set is empty
set -eu

ROOT=$1
ARM=$2

RULES="$ROOT/firewall/rules"
rm -rf "$ROOT/firewall"
mkdir -p "$RULES"

# rule <id> <priority> <action> <status> <body> <condition-kind> <condition-value>
rule() {
  ID=$1; PRI=$2; ACT=$3; ST=$4; BODY=$5; KIND=$6; VAL=$7
  cat > "$RULES/$ID.rule" <<EOF
id=$ID
priority=$PRI
mode=enforce
expires=0
action=$ACT
status=$ST
body=$BODY
location=
delay-ms=0
limit=0
window-ms=0
retry-after=0
header-name=
header-value=
group=all
cond=$KIND|is|$VAL
EOF
}

case "$ARM" in
  scan)
    # TEN RULES, NONE OF WHICH MATCH /health. Every request walks all of them
    # and takes no action, which is exactly the cost of having a rule set at
    # all — the floor, before any rule fires.
    I=1
    while [ "$I" -le 10 ]; do
      rule "miss-$I" "$I" gate 403 'no' path-prefix "/nothing-$I"
      I=$((I + 1))
    done
    ;;
  gate)
    # ONE RULE THAT FIRES on /health: the walk plus the action plus a 403.
    rule "gate-health" 1 gate 403 'gated' path-prefix /health
    ;;
  none)
    ;;   # an armed chain with an empty rule set
  *)
    echo "fw_rules: unknown arm '$ARM'" >&2
    exit 2
    ;;
esac
