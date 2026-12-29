#!/usr/bin/env bash
# Turns `terraform show -json <plan>` (stdin) into the Markdown an approver reads:
# counts, then every resource that changes, destroys and replacements first.
#
#   terraform -chdir=foundation show -json tfplan | scripts/plan-summary.sh foundation hml
#
# Addresses and actions only, never values: the run page is public. The job log has the
# full plan, where Terraform masks what is marked sensitive.
set -euo pipefail

LAYER="${1:?usage: plan-summary.sh <layer> <environment>}"
ENVIRONMENT="${2:?usage: plan-summary.sh <layer> <environment>}"

jq -r --arg layer "$LAYER" --arg env "$ENVIRONMENT" '
  def verb:
    if . == ["create"] then "create"
    elif . == ["update"] then "update"
    elif . == ["delete"] then "destroy"
    elif (index("delete") != null and index("create") != null) then "replace"
    elif . == ["forget"] then "forget"
    else join("+") end;
  def rank: {"destroy":0,"replace":1,"forget":2,"update":3,"create":4}[.] // 5;

  [.resource_changes[]? | {address, verb: (.change.actions | verb)}
    | select(.verb != "no-op" and .verb != "read")]
  | sort_by([(.verb | rank), .address]) as $c
  | ($c | map(select(.verb == "destroy" or .verb == "replace")) | length) as $gone
  | "## `\($layer)` — \($env)",
    "",
    (if ($c | length) == 0 then "No resource changes."
     else
       ($c | group_by(.verb) | sort_by(.[0].verb | rank)
           | map("**\(length)** to \(.[0].verb)") | join(" · ")),
       (if $gone > 0 then "", "> [!WARNING]", "> \($gone) resource(s) will be destroyed or replaced." else empty end),
       "",
       "| Action | Resource |",
       "|---|---|",
       ($c[] | "| \(.verb) | `\(.address | gsub("\\|"; "\\|"))` |")
     end),
    ""
'
