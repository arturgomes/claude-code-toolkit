'use strict';

// PreToolUse guard: no commit, push or PR for an overnight investigation until the user approves it.
// An investigation is a checkout whose git dir holds an `overnight-ticket` marker, or whose branch is
// investigate/<TICKET>-*, or any command naming an investigate/<TICKET> ref.
//   not ticked in a morning briefing → deny;
//   ticked `- [x] approve <TICKET>`  → ask: the human confirms in the UI. A ticked line is a review aid,
//   not proof; the model can write the vault, so the click is the approval (headless runs cannot click).
// Matching is on the whole command string, so env/command/bash -c/subshell/absolute-path wrappers do
// not hide the git verb. Unrelated commands are left alone ({}).
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');
const { readStdin } = require('../adversarial/lib/hook');
const { stripHeredocBodies } = require('../adversarial/lib/bash-write');

const TICKET = '[A-Z][A-Z0-9]+-\\d+';
const REF_RE = new RegExp(`investigate/(${TICKET})`);
const GIT_WRITE_RE = /\bgit\b[^;&|\n]*?\s(?:commit|commit-tree|merge|cherry-pick|revert|am|rebase|pull|update-ref|notes|replace|push)\b/;
const PR_RE = /\bgh\b[^;&|\n]*?\s(?:pr\s+(?:create|new)|api\b[^;&|\n]*\/pulls\b)/;
const MCP_WRITE_RE = /(create_pull_request|push_files|create_or_update_file|create_branch|merge_pull_request)$/;
const unquote = (t) => t.replace(/^[("']+|[)"';]+$/g, '');

function git(dir, args) {
  try {
    return execFileSync('git', ['-C', dir, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  } catch {
    return '';
  }
}

// The ticket an investigation checkout belongs to: the marker survives branch renames and detached HEADs.
function ticketOf(dir) {
  const gitDir = git(dir, ['rev-parse', '--absolute-git-dir']);
  if (!gitDir) return '';
  try {
    const marker = fs.readFileSync(path.join(gitDir, 'overnight-ticket'), 'utf8').trim();
    if (new RegExp(`^${TICKET}$`).test(marker)) return marker;
  } catch {
    // no marker
  }
  return (REF_RE.exec(git(dir, ['branch', '--show-current'])) ?? [])[1] ?? '';
}

// cwd plus every directory the command names (cd targets, -C, --git-dir/--work-tree, path operands).
function candidateDirs(command, cwd) {
  const dirs = new Set([cwd]);
  for (const raw of command.match(/"[^"]*"|'[^']*'|\S+/g) ?? []) {
    const t = unquote(raw).replace(/^--(git-dir|work-tree)=/, '');
    if (!/^(\/|\.{1,2}(\/|$)|~\/)/.test(t)) continue;
    const p = path.resolve(cwd, t.replace(/^~(?=\/)/, os.homedir()));
    try {
      dirs.add(fs.statSync(p).isDirectory() ? p : path.dirname(p));
    } catch {
      // not a path on disk
    }
    if (dirs.size > 25) break;
  }
  return [...dirs];
}

function bashTickets(command, cwd) {
  const cmd = stripHeredocBodies(command);
  if (!GIT_WRITE_RE.test(cmd) && !PR_RE.test(cmd)) return [];
  const tickets = new Set();
  for (const m of cmd.matchAll(new RegExp(REF_RE.source, 'g'))) tickets.add(m[1]);
  for (const d of candidateDirs(cmd, cwd)) {
    const t = ticketOf(d);
    if (t) tickets.add(t);
  }
  return [...tickets];
}

function isTicked(ticket) {
  const vault = process.env.OBSIDIAN_VAULT_PATH || path.join(os.homedir(), 'Documents', 'Obsidian-Vault');
  const root = path.join(vault, '02-Notes', 'Reports', 'Overnight');
  const ticked = new RegExp(`^\\s*[-*] \\[[xX]\\] approve ${ticket}(?![0-9])`, 'm');
  let dates = [];
  try {
    dates = fs.readdirSync(root);
  } catch {
    return false;
  }
  return dates.some((d) => {
    try {
      return ticked.test(fs.readFileSync(path.join(root, d, 'morning-briefing.md'), 'utf8'));
    } catch {
      return false;
    }
  });
}

const out = (decision, why) => ({ hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: decision, permissionDecisionReason: why } });

function decide(payload) {
  if (/^(off|0|false)$/i.test(process.env.CI_APPROVAL_GUARD ?? '')) return {};
  const input = payload.tool_input ?? {};
  const name = payload.tool_name ?? '';
  const cwd = payload.cwd || process.cwd();
  // Overnight (set by the launcher in claude's own env, out of reach of the model's shell): no commit,
  // push or PR anywhere, approved or not.
  if (process.env.OVERNIGHT_RUN === '1') {
    const cmd = name === 'Bash' ? stripHeredocBodies(String(input.command ?? '')) : '';
    if ((cmd && (GIT_WRITE_RE.test(cmd) || PR_RE.test(cmd))) || MCP_WRITE_RE.test(name)) {
      return out('deny', 'Overnight run: no commit, push or PR. Leave the change uncommitted and describe it in the report.');
    }
  }
  const tickets = name === 'Bash'
    ? bashTickets(String(input.command ?? ''), cwd)
    : MCP_WRITE_RE.test(name) ? [...JSON.stringify(input).matchAll(new RegExp(REF_RE.source, 'g'))].map((m) => m[1]) : [];
  const unticked = tickets.filter((t) => !isTicked(t));
  if (unticked.length) {
    return out('deny', `Blocked: ${unticked.join(', ')} is an overnight investigation and is not approved. Review its report, ` +
      `tick "- [x] approve ${unticked[0]}" in 02-Notes/Reports/Overnight/<date>/morning-briefing.md, then retry; ` +
      'you will be asked to confirm. Set CI_APPROVAL_GUARD=off to bypass.');
  }
  if (tickets.length) return out('ask', `Overnight investigation ${tickets.join(', ')} is ticked in the morning briefing. Confirm this commit/push/PR yourself.`);
  return {};
}

readStdin().then((input) => {
  let res = {};
  try {
    res = decide(JSON.parse(input || '{}'));
  } catch {
    // unparseable payload: nothing this guard can attribute to an investigation
  }
  process.stdout.write(JSON.stringify(res) + '\n');
});
