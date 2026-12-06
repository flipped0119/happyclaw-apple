#!/usr/bin/env node
/**
 * Release gate verifying that a commit (or its associated merged Pull Request head SHA)
 * has a passing `HappyClaw Opus Review` commit status before allowing TestFlight upload.
 *
 * Prevents bypassing PR protection via direct push to `main` or manual dispatch without
 * independent Opus 5.5 review.
 */

import { execFileSync } from 'node:child_process';

const DEFAULT_CONTEXT = 'HappyClaw Opus Review';

export function latestStatusForContext(statuses, context = DEFAULT_CONTEXT) {
  if (!Array.isArray(statuses)) return null;
  return statuses.find((s) => s && s.context === context) || null;
}

export function isApprovedByStatuses(statuses, context = DEFAULT_CONTEXT) {
  const latest = latestStatusForContext(statuses, context);
  return latest?.state === 'success';
}

function ghJson(args) {
  const raw = execFileSync('gh', args, { encoding: 'utf8', maxBuffer: 10 * 1024 * 1024 });
  return JSON.parse(raw);
}

function runSelfTest() {
  const pass = [{ context: DEFAULT_CONTEXT, state: 'success' }, { context: DEFAULT_CONTEXT, state: 'failure' }];
  const fail = [{ context: DEFAULT_CONTEXT, state: 'failure' }, { context: DEFAULT_CONTEXT, state: 'success' }];
  const pending = [{ context: DEFAULT_CONTEXT, state: 'pending' }];
  const other = [{ context: 'SwiftPM Unit Tests', state: 'success' }];

  if (!isApprovedByStatuses(pass)) throw new Error('Expected newest success to pass');
  if (isApprovedByStatuses(fail)) throw new Error('Expected newest failure to block');
  if (isApprovedByStatuses(pending)) throw new Error('Expected pending to block');
  if (isApprovedByStatuses(other)) throw new Error('Expected unrelated context to block');
  console.log('ci/verify_opus_review_gate.mjs self-test passed (4/4)');
}

function main() {
  if (process.argv.includes('--self-test')) {
    runSelfTest();
    return;
  }

  if (process.env.SKIP_OPUS_GATE === 'true') {
    console.log('::warning::Skipping HappyClaw Opus Review gate by explicit workflow_dispatch override.');
    return;
  }

  const repo = process.env.GITHUB_REPOSITORY;
  const sha = process.env.COMMIT_SHA || process.env.GITHUB_SHA;
  const context = process.env.REVIEW_STATUS_CONTEXT || DEFAULT_CONTEXT;

  if (!repo || !sha) {
    console.error('Missing GITHUB_REPOSITORY or COMMIT_SHA');
    process.exit(2);
  }

  // 1. Check commit status directly on the release commit SHA.
  const directStatuses = ghJson(['api', `/repos/${repo}/commits/${sha}/statuses?per_page=50`]);
  if (isApprovedByStatuses(directStatuses, context)) {
    console.log(`Opus Review Gate PASSED directly on commit ${sha.slice(0, 7)} (${context}=success).`);
    return;
  }

  // 2. For squash / merge commits on main, inspect merged PRs associated with this commit
  //    and accept if the merged PR's head commit carries `HappyClaw Opus Review == success`.
  const pulls = ghJson(['api', `/repos/${repo}/commits/${sha}/pulls`]);
  if (Array.isArray(pulls)) {
    for (const pr of pulls) {
      const prHeadSha = pr?.head?.sha;
      if (!prHeadSha || !pr?.merged_at) continue;
      const prStatuses = ghJson(['api', `/repos/${repo}/commits/${prHeadSha}/statuses?per_page=50`]);
      if (isApprovedByStatuses(prStatuses, context)) {
        console.log(
          `Opus Review Gate PASSED via merged PR #${pr.number} head ${prHeadSha.slice(0, 7)} (${context}=success).`,
        );
        return;
      }
    }
  }

  const directLatest = latestStatusForContext(directStatuses, context);
  const stateDesc = directLatest ? `${directLatest.state} (${directLatest.description || ''})` : 'missing';
  console.error(
    `::error::TestFlight upload blocked: commit ${sha.slice(0, 7)} does not have a passing "${context}" status (current: ${stateDesc}). Submit a PR and wait for HappyClaw Opus 5.5 review approval first.`,
  );
  process.exit(1);
}

try {
  main();
} catch (err) {
  console.error(`verify_opus_review_gate failed: ${err.message}`);
  process.exit(1);
}
