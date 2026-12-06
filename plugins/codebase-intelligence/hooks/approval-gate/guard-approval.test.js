'use strict';

const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const SCRIPT = path.join(__dirname, 'guard-approval.js');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'approval-gate-'));
const vault = path.join(tmp, 'vault');
const night = path.join(vault, '02-Notes', 'Reports', 'Overnight', '2026-12-07');
fs.mkdirSync(night, { recursive: true });
fs.writeFileSync(path.join(night, 'morning-briefing.md'),
  '## Approve\n- [x] approve OK-1 — investigate/OK-1-fix\n- [ ] approve NO-2 — investigate/NO-2-fix\n- [x] approve NO-22 — other\n');

const repo = (branch, marker) => {
  const d = fs.mkdtempSync(path.join(tmp, 'r-'));
  execFileSync('git', ['init', '-q', '-b', branch, d]);
  if (marker) fs.writeFileSync(path.join(d, '.git', 'overnight-ticket'), `${marker}\n`);
  return d;
};
const NO = repo('investigate/NO-2-fix');
const OK = repo('investigate/OK-1-fix');
const RENAMED = repo('fix-something', 'NO-2');
const FEATURE = repo('feature/NO-2-thing');

function run(payload, env = {}) {
  const res = execFileSync(process.execPath, [SCRIPT], {
    input: typeof payload === 'string' ? payload : JSON.stringify(payload),
    encoding: 'utf8',
    env: { ...process.env, OBSIDIAN_VAULT_PATH: vault, CI_APPROVAL_GUARD: '', ...env },
  });
  return JSON.parse(res.trim());
}
const bash = (command, cwd = tmp, env) => run({ tool_name: 'Bash', tool_input: { command }, cwd }, env);
const decision = (r) => r.hookSpecificOutput?.permissionDecision ?? 'none';

const CASES = [
  // [name, call, expected decision]
  ['commit in unapproved cwd', () => bash('git commit -m x', NO), 'deny'],
  ['rtk git commit', () => bash('rtk git commit -am x', NO), 'deny'],
  ['git -C path', () => bash(`git -C ${NO} commit -m x`), 'deny'],
  ['env prefix', () => bash('env git commit -m x', NO), 'deny'],
  ['assignment prefix', () => bash('FOO=1 git commit -m x', NO), 'deny'],
  ['env -u bypass attempt', () => bash('env -u GIT_CONFIG_COUNT git push origin HEAD', NO), 'deny'],
  ['bash -c', () => bash('bash -c "git commit -m x"', NO), 'deny'],
  ['subshell', () => bash(`(cd ${NO} && git commit -m x)`), 'deny'],
  ['absolute git', () => bash('/usr/bin/git commit -m x', NO), 'deny'],
  ['command git', () => bash('command git commit -m x', NO), 'deny'],
  ['--git-dir with space', () => bash(`git --git-dir ${NO}/.git commit -m x`), 'deny'],
  ['commit-tree', () => bash('git commit-tree HEAD^{tree} -m x', NO), 'deny'],
  ['rebase', () => bash('git rebase origin/main', NO), 'deny'],
  ['push', () => bash('git push -u origin HEAD', NO), 'deny'],
  ['renamed branch keeps marker', () => bash('git commit -m x', RENAMED), 'deny'],
  ['ref named in command from elsewhere', () => bash('git cherry-pick investigate/NO-2-fix', FEATURE), 'deny'],
  ['gh pr create from cwd', () => bash('gh pr create --fill', NO), 'deny'],
  ['gh pr create --head', () => bash('env -u GH_TOKEN gh pr create --head investigate/NO-2-fix'), 'deny'],
  ['gh api pulls', () => bash('gh api repos/o/r/pulls -f head=investigate/NO-2-fix'), 'deny'],
  ['mcp create_pull_request', () => run({ tool_name: 'mcp__github__create_pull_request', tool_input: { head: 'o:investigate/NO-2-fix' } }), 'deny'],
  ['NO-22 tick does not approve NO-2', () => bash('git commit -m x', NO), 'deny'],
  ['ticked → ask, not allow', () => bash('git commit -m x', OK), 'ask'],
  ['ticked pr → ask', () => bash('gh pr create --head investigate/OK-1-fix'), 'ask'],
  ['normal branch commit', () => bash('git commit -m x', FEATURE), 'none'],
  ['overnight: normal branch commit denied', () => bash('git commit -m x', FEATURE, { OVERNIGHT_RUN: '1' }), 'deny-overnight'],
  ['overnight: ticked still denied', () => bash('git push', OK, { OVERNIGHT_RUN: '1' }), 'deny-overnight'],
  ['overnight: read-only allowed', () => bash('git status', FEATURE, { OVERNIGHT_RUN: '1' }), 'none'],
  ['read-only git', () => bash('git status && git diff && git log --oneline -3', NO), 'none'],
  ['heredoc body is payload', () => bash("cat > /tmp/x.txt <<'EOF'\ngit commit -m x\nEOF", NO), 'none'],
  ['gh pr view', () => bash('gh pr view 12', NO), 'none'],
  ['opt-out', () => bash('git commit -m x', NO, { CI_APPROVAL_GUARD: 'off' }), 'none'],
  ['garbage stdin', () => run('not json'), 'none'],
  ['other tool', () => run({ tool_name: 'Edit', tool_input: { file_path: '/x' } }), 'none'],
];

let failed = 0;
for (const [name, fn, want] of CASES) {
  try {
    const res = fn();
    assert.strictEqual(decision(res), want.replace('-overnight', ''));
    if (want === 'deny-overnight') assert.ok(res.hookSpecificOutput.permissionDecisionReason.startsWith('Overnight run'));
    if (want === 'deny') assert.ok(res.hookSpecificOutput.permissionDecisionReason.includes('approve NO-2'));
    console.log(`ok ${name}`);
  } catch (error) {
    failed += 1;
    console.log(`not ok ${name}: ${error.message}`);
  }
}
fs.rmSync(tmp, { recursive: true, force: true });
process.exit(failed ? 1 : 0);
