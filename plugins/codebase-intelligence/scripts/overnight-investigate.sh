#!/usr/bin/env bash
# Overnight investigations: one headless /prp-investigate per ticket a JQL returns (sequential),
# then one /prp-investigate --briefing that writes the morning briefing note in the vault.
#
#   overnight-investigate.sh                  # run now
#   overnight-investigate.sh --dry-run        # list tickets and skip decisions; run nothing
#   overnight-investigate.sh --install-timer  # nightly systemd user timer (OVERNIGHT_AT, default 01:00)
#   overnight-investigate.sh --self-test      # ledger logic check
#
# Config (sourced): ~/.config/codebase-intelligence/overnight.env
#   OVERNIGHT_JIRA_SITE   Atlassian site prefix or cloudId (required)
#   OVERNIGHT_JQL         ticket query (default: assigned to me, not done)
#   OVERNIGHT_WORKDIR     cwd for every run: where CLAUDE.md and the repos live (default: $PWD)
#   OVERNIGHT_VAULT       vault folder, read to verify reports (default: ~/Documents/Obsidian-Vault)
#   OVERNIGHT_OBSIDIAN_URL  Obsidian REST API the vault MCP needs (default: http://127.0.0.1:27123)
#   OVERNIGHT_MCP_ALLOW   regex of MCP tools the run may use; every other MCP tool is denied
#   OVERNIGHT_MAX_TICKETS / OVERNIGHT_TIMEOUT / OVERNIGHT_BUDGET_USD / OVERNIGHT_MODEL / OVERNIGHT_AT
#   OVERNIGHT_MAX_ATTEMPTS  failed/partial runs per unchanged ticket before it is parked (default 2)
#   OVERNIGHT_LATEST_START  a timer run that starts after this HH:MM is skipped (default 06:00)
#   OVERNIGHT_PLUGIN_DIR  plugin checkout to load with --plugin-dir (until the command is released)
#
# Safety (shared/read-only-mandate.md) is mechanical, not prose:
#   - git push is impossible: every push URL is rewritten to a dead helper via GIT_CONFIG_* env;
#   - git commit is refused: core.hooksPath points at hooks that exit 1 (approval-gate hook covers --no-verify);
#   - gh is unauthenticated (GH_TOKEN=invalid);
#   - every MCP tool outside OVERNIGHT_MCP_ALLOW is denied, rebuilt from the live tool list each run;
#   - Edit is denied in every repo checkout under OVERNIGHT_WORKDIR not on an investigate/* branch.
set -uo pipefail

CONF="${OVERNIGHT_CONF:-$HOME/.config/codebase-intelligence/overnight.env}"
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"
: "${OVERNIGHT_JQL:=assignee = currentUser() AND statusCategory != Done ORDER BY priority DESC, updated DESC}"
: "${OVERNIGHT_WORKDIR:=$PWD}"
: "${OVERNIGHT_VAULT:=$HOME/Documents/Obsidian-Vault}"
: "${OVERNIGHT_OBSIDIAN_URL:=http://127.0.0.1:27123}"
: "${OVERNIGHT_MCP_ALLOW:=^mcp__(ultimate-obsidian__(read_note|read_batch|check_exists|list_vault|search_vault|search_kb|search_sessions|grep_note|create_or_update_note|manage_frontmatter|index_note|get_vault_info|check_health)|postgres__.*|serena__(find_symbol|find_referencing_symbols|get_symbols_overview|search_for_pattern|list_dir|find_file|activate_project|read_memory|list_memories|check_onboarding_performed|initial_instructions|get_current_config)|claude_ai_Atlassian_MCP__(getJiraIssue|searchJiraIssuesUsingJql|listJiraIssueComments|getConfluenceContent|searchConfluence|search|discover|executeRead|getAccessibleAtlassianResources|atlassianUserInfo))$}"
: "${OVERNIGHT_MAX_TICKETS:=10}"
: "${OVERNIGHT_TIMEOUT:=90m}"
: "${OVERNIGHT_BUDGET_USD:=15}"
: "${OVERNIGHT_MODEL:=}"
: "${OVERNIGHT_PLUGIN_DIR:=}"
: "${OVERNIGHT_AT:=01:00}"
: "${OVERNIGHT_MAX_ATTEMPTS:=2}"
: "${OVERNIGHT_LATEST_START:=06:00}"

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
BASE_SETTINGS="$SCRIPT_DIR/overnight-settings.json"
SETTINGS="$BASE_SETTINGS"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/codebase-intelligence/overnight"
LEDGER="$STATE/ledger.tsv" # TICKET<TAB>jira-updated<TAB>complete|fail<N>
TAB=$'\t'

# Mechanical write blocks, inherited by claude and every shell it spawns.
export OVERNIGHT_RUN=1 # approval-gate hook: no commit/push/PR at all while set (hook env, not the shell's)
export GH_TOKEN=invalid-overnight GITHUB_TOKEN=invalid-overnight
# No commits overnight either (the user approves in the morning briefing first): commit, merge-commit
# and commit-msg hooks all point at refusing scripts; the approval-gate hook covers --no-verify.
NO_COMMIT_HOOKS="$STATE/no-commit-hooks"
mkdir -p "$NO_COMMIT_HOOKS"
for h in pre-commit commit-msg pre-merge-commit pre-applypatch; do
  printf '#!/bin/sh\necho "overnight run: commits wait for approval in the morning briefing" >&2\nexit 1\n' > "$NO_COMMIT_HOOKS/$h"
  chmod +x "$NO_COMMIT_HOOKS/$h"
done
export GIT_CONFIG_COUNT=4 \
  GIT_CONFIG_KEY_0=url.disabled-by-overnight://.pushInsteadOf GIT_CONFIG_VALUE_0=https:// \
  GIT_CONFIG_KEY_1=url.disabled-by-overnight://.pushInsteadOf GIT_CONFIG_VALUE_1=git@ \
  GIT_CONFIG_KEY_2=url.disabled-by-overnight://.pushInsteadOf GIT_CONFIG_VALUE_2=ssh:// \
  GIT_CONFIG_KEY_3=core.hooksPath GIT_CONFIG_VALUE_3="$NO_COMMIT_HOOKS"

ledger_state() { awk -F'\t' -v k="$1" -v u="$2" '$1==k && $2==u {print $3}' "$LEDGER" 2>/dev/null; }

should_skip() { # complete, or parked after OVERNIGHT_MAX_ATTEMPTS failures on the same update
  local s; s="$(ledger_state "$1" "$2")"
  [ "$s" = complete ] && return 0
  [[ "$s" =~ ^fail([0-9]+)$ ]] && [ "${BASH_REMATCH[1]}" -ge "$OVERNIGHT_MAX_ATTEMPTS" ]
}

record() { # key updated complete|fail
  local s="$3" prev
  if [ "$s" = fail ]; then
    prev="$(ledger_state "$1" "$2")"
    if [[ "$prev" =~ ^fail([0-9]+)$ ]]; then s="fail$(( BASH_REMATCH[1] + 1 ))"; else s=fail1; fi
  fi
  mkdir -p "$(dirname "$LEDGER")"
  { grep -v "^$1$TAB" "$LEDGER" 2>/dev/null; printf '%s\t%s\t%s\n' "$1" "$2" "$s"; } > "$LEDGER.tmp"
  mv "$LEDGER.tmp" "$LEDGER"
}

self_test() {
  LEDGER="$(mktemp)"; OVERNIGHT_MAX_ATTEMPTS=2; local ok=0
  should_skip A-1 t1 && { echo "FAIL empty ledger"; ok=1; }
  record A-1 t1 complete; should_skip A-1 t1 || { echo "FAIL complete must skip"; ok=1; }
  should_skip A-1 t2 && { echo "FAIL newer update must rerun"; ok=1; }
  record A-1 t2 fail; should_skip A-1 t2 && { echo "FAIL one failure must retry"; ok=1; }
  record A-1 t2 fail; should_skip A-1 t2 || { echo "FAIL two failures must park"; ok=1; }
  [ "$(grep -c '^A-1' "$LEDGER")" = 1 ] || { echo "FAIL duplicate row"; ok=1; }
  should_skip A-10 t1 && { echo "FAIL prefix match"; ok=1; }
  record A-1 t3 fail; [ "$(ledger_state A-1 t3)" = fail1 ] || { echo "FAIL new update resets count"; ok=1; }
  rm -f "$LEDGER"; [ $ok = 0 ] && echo "self-test OK"; return $ok
}

claude_p() { # $1 prompt, $2 timeout, $3 output format (default json)
  local args=(-p "$1" --permission-mode auto --settings "$SETTINGS" --output-format "${3:-json}"
              --max-budget-usd "$OVERNIGHT_BUDGET_USD")
  [ "${3:-}" = stream-json ] && args+=(--verbose)
  [ -n "$OVERNIGHT_MODEL" ] && args+=(--model "$OVERNIGHT_MODEL")
  [ -n "$OVERNIGHT_PLUGIN_DIR" ] && args+=(--plugin-dir "$OVERNIGHT_PLUGIN_DIR")
  (cd "$OVERNIGHT_WORKDIR" && timeout --kill-after=60 "$2" claude "${args[@]}" < /dev/null)
}

protected_checkouts() { # repo checkouts under WORKDIR (depth <= 2) not on an investigate/* branch
  find "$OVERNIGHT_WORKDIR" -mindepth 2 -maxdepth 3 -name .git 2>/dev/null | while read -r g; do
    local d; d="$(dirname "$g")"
    case "$(git -C "$d" branch --show-current 2>/dev/null)" in investigate/*) ;; *) echo "$d" ;; esac
  done
}

build_settings() { # base deny rules + every non-allowed MCP tool + Edit on protected checkouts
  local tools="$RUN/tools.txt" dirs="$RUN/protected.txt"
  SETTINGS="$BASE_SETTINGS" claude_p "reply OK" 10m stream-json \
    | jq -r 'select(.type=="system" and .subtype=="init") | .tools[]' > "$tools"
  [ -s "$tools" ] || return 1
  protected_checkouts > "$dirs"
  jq --rawfile tools "$tools" --rawfile dirs "$dirs" --arg allow "$OVERNIGHT_MCP_ALLOW" '
    .permissions.deny += ([$tools | split("\n")[] | select(startswith("mcp__")) | select(test($allow) | not)]
                        + [$dirs | split("\n")[] | select(length > 0) | "Edit(/" + . + "/**)"])
  ' "$BASE_SETTINGS" > "$RUN/settings.json" && SETTINGS="$RUN/settings.json"
}

list_tickets() {
  claude_p "Use the Atlassian searchJiraIssuesUsingJql tool (cloudId: $OVERNIGHT_JIRA_SITE, fields [\"updated\"], maxResults $OVERNIGHT_MAX_TICKETS) to run this JQL, following nextPageToken only up to $OVERNIGHT_MAX_TICKETS issues:
$OVERNIGHT_JQL
Then print ONLY one line per issue, in result order: KEY<TAB>UPDATED, with UPDATED copied exactly as Jira returned it. No other text." 15m \
    | jq -r '.result // empty' > "$RUN/listing.raw"
  grep -E "^[A-Z][A-Z0-9]+-[0-9]+$TAB[^[:space:]]+$" "$RUN/listing.raw" | head -n "$OVERNIGHT_MAX_TICKETS"
}

report_status() { # frontmatter status of tonight's report, or empty when there is none
  sed -n 's/^status: *\([a-z]*\).*/\1/p' "$OVERNIGHT_VAULT/02-Notes/Reports/Overnight/$DATE/$1.md" 2>/dev/null | head -1
}

gate_selftest() { # the approval-gate hook must deny an unapproved investigation commit, or nothing runs
  local probe res
  probe="$(mktemp -d)" && git init -q -b investigate/OVERNIGHT-0-probe "$probe" || return 1
  res="$(printf '{"tool_name":"Bash","tool_input":{"command":"git commit -m probe"},"cwd":"%s"}' "$probe" \
    | OVERNIGHT_RUN=0 bash "$SCRIPT_DIR/run-node-hook.sh" "$SCRIPT_DIR/../hooks/approval-gate/guard-approval.js")"
  rm -rf "$probe"
  [[ "$res" == *'"permissionDecision":"deny"'* ]]
}

fail_run() { echo "$(date -Is) ABORT: $1" >> "$RUN/launcher.log"; echo "overnight: $1" >&2; exit 1; }

install_timer() {
  local unit="$HOME/.config/systemd/user" run="$STATE/run.sh"
  mkdir -p "$unit" "$STATE"
  # shortcut: pinned to this script's path; rerun --install-timer after moving or releasing the plugin.
  printf '#!/usr/bin/env bash\nexport PATH=%q\nexec bash %q\n' "$PATH" "$SCRIPT_DIR/overnight-investigate.sh" > "$run"
  chmod +x "$run"
  cat > "$unit/overnight-investigate.service" <<EOF
[Unit]
Description=codebase-intelligence overnight investigations + morning briefing

[Service]
Type=oneshot
ExecStart=$run
EOF
  cat > "$unit/overnight-investigate.timer" <<EOF
[Unit]
Description=Nightly codebase-intelligence investigations

[Timer]
OnCalendar=*-*-* $OVERNIGHT_AT
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl --user daemon-reload && systemctl --user enable --now overnight-investigate.timer
  systemctl --user list-timers overnight-investigate.timer --no-pager
}

case "${1:-}" in
  --self-test) self_test; exit $? ;;
  --install-timer) install_timer; exit $? ;;
  --dry-run|"") ;;
  *) sed -n '2,9p' "$0"; exit 2 ;;
esac
DRY="${1:-}"

: "${OVERNIGHT_JIRA_SITE:?set OVERNIGHT_JIRA_SITE in $CONF}"
for b in claude jq timeout flock curl; do command -v "$b" >/dev/null || { echo "missing: $b" >&2; exit 1; }; done

# A timer that catches up after suspend must not start a night's batch in the user's morning.
if [ -n "${INVOCATION_ID:-}" ] && [ "$(date +%H%M)" -gt "${OVERNIGHT_LATEST_START/:/}" ]; then
  echo "overnight: started after $OVERNIGHT_LATEST_START, skipping" >&2; exit 0
fi

mkdir -p "$STATE"
exec 9>"$STATE/lock"
flock -n 9 || { echo "another overnight run is active" >&2; exit 0; }

DATE="$(date +%F)"
RUN="$STATE/runs/$DATE"
mkdir -p "$RUN"
LOG="$RUN/run.log"
[ "$DRY" = "--dry-run" ] && LOG="$RUN/dry-run.log"
: > "$LOG"
echo "$(date -Is) start jql=[$OVERNIGHT_JQL] workdir=$OVERNIGHT_WORKDIR" >> "$RUN/launcher.log"

curl -s -o /dev/null --max-time 10 "$OVERNIGHT_OBSIDIAN_URL" \
  || fail_run "vault API unreachable at $OVERNIGHT_OBSIDIAN_URL — leave Obsidian running overnight"
gate_selftest || fail_run "approval-gate hook did not deny its probe (node missing or hook broken)"
build_settings || fail_run "could not read the session tool list to build deny rules"

TICKETS="$(list_tickets)"
if [ -z "$TICKETS" ]; then
  [ -s "$RUN/listing.raw" ] && fail_run "ticket listing returned text but no KEY<TAB>UPDATED lines — see $RUN/listing.raw"
  echo "$(date -Is) no tickets match" >> "$RUN/launcher.log"
fi

while IFS="$TAB" read -r key updated; do
  [ -z "$key" ] && continue
  if should_skip "$key" "$updated"; then
    printf '%s\tskipped-%s\t-\t-\n' "$key" "$(ledger_state "$key" "$updated")" >> "$LOG"; continue
  fi
  if [ "$DRY" = "--dry-run" ]; then
    printf '%s\twould-run\t%s\t-\n' "$key" "$updated" >> "$LOG"; continue
  fi
  echo "$(date -Is) run $key" >> "$RUN/launcher.log"
  claude_p "/codebase-intelligence:prp-investigate $key --date $DATE" "$OVERNIGHT_TIMEOUT" \
    > "$RUN/$key.json" 2> "$RUN/$key.err"
  rc=$?
  sid="$(jq -r '.session_id // "-"' "$RUN/$key.json" 2>/dev/null)"
  status="$(report_status "$key")"
  # The vault report, not the model's last line, decides: only a complete report parks the ticket.
  if [ "$status" = complete ]; then record "$key" "$updated" complete; else record "$key" "$updated" fail; fi
  if [ -n "$status" ]; then outcome="report-$status"
  elif [ $rc = 124 ] || [ $rc = 137 ]; then outcome=timeout-no-report
  else outcome="error-no-report(rc=$rc)"; fi
  printf '%s\t%s\t%s\t%s\n' "$key" "$outcome" "$updated" "$sid" >> "$LOG"
done <<< "$TICKETS"

if [ "$DRY" = "--dry-run" ]; then cat "$LOG"; echo "deny rules: $(jq '.permissions.deny | length' "$SETTINGS")"; exit 0; fi

claude_p "/codebase-intelligence:prp-investigate --briefing $DATE
Run log (ticket, outcome, jira updated, session id — resume a session with: claude --resume <id>):
$(cat "$LOG")" 30m > "$RUN/briefing.json" 2> "$RUN/briefing.err"
[ -f "$OVERNIGHT_VAULT/02-Notes/Reports/Overnight/$DATE/morning-briefing.md" ] \
  || fail_run "morning briefing not written — raw run log: $LOG"
echo "$(date -Is) done" >> "$RUN/launcher.log"
