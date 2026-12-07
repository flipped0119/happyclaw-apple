#!/usr/bin/env node
/**
 * Release gate verifying that the ACTUAL checked-out commit (or its merged Pull Request head
 * where `merge_commit_sha === sha`) has a passing `HappyClaw Opus Review` commit status before
 * allowing TestFlight upload.
 *
 * Uses GitHub's combined status endpoint (`/commits/{sha}/status`) which returns the latest
 * status per context without pagination truncation.
 */

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';

const DEFAULT_CONTEXT = 'HappyClaw Opus Review';

export function findContextStatus(combinedStatusPayload, context = DEFAULT_CONTEXT) {
  const list = Array.isArray(combinedStatusPayload?.statuses)
    ? combinedStatusPayload.statuses
    : Array.isArray(combinedStatusPayload)
      ? combinedStatusPayload
      : [];
  return list.find((s) => s && s.context === context) || null;
}

export function evaluateOpusReviewGate({
  repo,
  sha,
  context = DEFAULT_CONTEXT,
  skipGate = false,
  actor = '',
  fetchCombinedStatus,
  fetchAssociatedPulls,
}) {
  if (skipGate) {
    return {
      allowed: true,
      mode: 'skipped',
      detail: `Skipped by explicit workflow_dispatch override (actor=${actor || 'unknown'})`,
    };
  }

  // 1. Direct combined commit status on the checked-out SHA.
  const directCombined = fetchCombinedStatus(repo, sha);
  const directStatus = findContextStatus(directCombined, context);
  if (directStatus?.state === 'success') {
    return {
      allowed: true,
      mode: 'direct',
      detail: `Passed directly on commit ${sha.slice(0, 7)} (${context}=success)`,
    };
  }

  // 2. Merged PR fallback: ONLY trust a merged PR whose `merge_commit_sha` equals `sha`
  //    so an unreviewed commit pushed directly to main can never piggyback on another PR.
  const pulls = fetchAssociatedPulls(repo, sha);
  if (Array.isArray(pulls)) {
    for (const pr of pulls) {
      if (!pr?.merged_at || pr.merge_commit_sha !== sha) continue;
      const prHeadSha = pr?.head?.sha;
      if (!prHeadSha) continue;
      const prCombined = fetchCombinedStatus(repo, prHeadSha);
      const prStatus = findContextStatus(prCombined, context);
      if (prStatus?.state === 'success') {
        return {
          allowed: true,
          mode: 'merged_pr',
          detail: `Passed via merged PR #${pr.number} (merge=${sha.slice(0, 7)}, head=${prHeadSha.slice(0, 7)}, ${context}=success)`,
        };
      }
    }
  }

  const stateDesc = directStatus
    ? `${directStatus.state}${directStatus.description ? ` (${directStatus.description})` : ''}`
    : 'missing';
  return {
    allowed: false,
    mode: 'blocked',
    detail: `Commit ${sha.slice(0, 7)} lacks passing "${context}" status (current: ${stateDesc}). Open a PR and pass HappyClaw Opus 5.5 review first.`,
  };
}

function defaultGhJson(args) {
  const raw = execFileSync('gh', args, { encoding: 'utf8', maxBuffer: 10 * 1024 * 1024 });
  return JSON.parse(raw);
}

function appendStepSummary(markdown) {
  const summaryPath = process.env.GITHUB_STEP_SUMMARY;
  if (!summaryPath) return;
  try {
    fs.appendFileSync(summaryPath, `${markdown}\n`, 'utf8');
  } catch {
    // Non-fatal
  }
}

function runSelfTest() {
  const stubStatus = (map) => (_repo, sha) => ({ statuses: map[sha] || [] });
  const stubPulls = (list) => () => list;

  // 1. Direct success passes
  const r1 = evaluateOpusReviewGate({
    repo: 'o/r',
    sha: 'aaaaaaa1',
    fetchCombinedStatus: stubStatus({ aaaaaaa1: [{ context: DEFAULT_CONTEXT, state: 'success' }] }),
    fetchAssociatedPulls: stubPulls([]),
  });
  if (!r1.allowed || r1.mode !== 'direct') throw new Error('Test 1 failed');

  // 2. Direct failure blocks
  const r2 = evaluateOpusReviewGate({
    repo: 'o/r',
    sha: 'bbbbbbb2',
    fetchCombinedStatus: stubStatus({ bbbbbbb2: [{ context: DEFAULT_CONTEXT, state: 'failure' }] }),
    fetchAssociatedPulls: stubPulls([]),
  });
  if (r2.allowed) throw new Error('Test 2 failed');

  // 3. Pending blocks
  const r3 = evaluateOpusReviewGate({
    repo: 'o/r',
    sha: 'ccccccc3',
    fetchCombinedStatus: stubStatus({ ccccccc3: [{ context: DEFAULT_CONTEXT, state: 'pending' }] }),
    fetchAssociatedPulls: stubPulls([]),
  });
  if (r3.allowed) throw new Error('Test 3 failed');

  // 4. Merged PR with matching merge_commit_sha passes via PR head SHA
  const r4 = evaluateOpusReviewGate({
    repo: 'o/r',
    sha: 'merge111',
    fetchCombinedStatus: stubStatus({
      merge111: [],
      prhead22: [{ context: DEFAULT_CONTEXT, state: 'success' }],
    }),
    fetchAssociatedPulls: stubPulls([
      { number: 42, merged_at: '2026-12-06T00:00:00Z', merge_commit_sha: 'merge111', head: { sha: 'prhead22' } },
    ]),
  });
  if (!r4.allowed || r4.mode !== 'merged_pr') throw new Error('Test 4 failed');

  // 5. Unrelated merged PR with mismatched merge_commit_sha MUST NOT piggyback
  const r5 = evaluateOpusReviewGate({
    repo: 'o/r',
    sha: 'direct99',
    fetchCombinedStatus: stubStatus({
      direct99: [],
      prhead22: [{ context: DEFAULT_CONTEXT, state: 'success' }],
    }),
    fetchAssociatedPulls: stubPulls([
      { number: 42, merged_at: '2026-12-06T00:00:00Z', merge_commit_sha: 'other888', head: { sha: 'prhead22' } },
    ]),
  });
  if (r5.allowed) throw new Error('Test 5 failed: mismatched merge_commit_sha must block');

  // 6. Explicit skip override works and tags mode=skipped
  const r6 = evaluateOpusReviewGate({
    repo: 'o/r',
    sha: 'unrev000',
    skipGate: true,
    actor: 'flipped0119',
    fetchCombinedStatus: stubStatus({}),
    fetchAssociatedPulls: stubPulls([]),
  });
  if (!r6.allowed || r6.mode !== 'skipped') throw new Error('Test 6 failed');

  // 7. Unrelated context only blocks
  const r7 = evaluateOpusReviewGate({
    repo: 'o/r',
    sha: 'ddddddd4',
    fetchCombinedStatus: stubStatus({ ddddddd4: [{ context: 'SwiftPM Unit Tests', state: 'success' }] }),
    fetchAssociatedPulls: stubPulls([]),
  });
  if (r7.allowed) throw new Error('Test 7 failed');

  console.log('ci/verify_opus_review_gate.mjs self-test passed (7/7)');
}

function main() {
  if (process.argv.includes('--self-test')) {
    runSelfTest();
    return;
  }

  const repo = process.env.GITHUB_REPOSITORY;
  const sha = (process.env.COMMIT_SHA || '').trim();
  const context = process.env.REVIEW_STATUS_CONTEXT || DEFAULT_CONTEXT;
  const skipGate = process.env.SKIP_OPUS_GATE === 'true';
  const actor = process.env.GITHUB_ACTOR || '';
  // Advisory: report a missing or failed review without blocking the upload. The review is no
  // longer a required check on main, so a PR can be merged before its review passes.
  const advisory = process.env.OPUS_GATE_ADVISORY === 'true';

  if (!repo || !sha) {
    console.error('Missing GITHUB_REPOSITORY or COMMIT_SHA (must pass checked-out `git rev-parse HEAD`)');
    process.exit(2);
  }

  console.log(`Verifying "${context}" for checked-out commit ${sha} in ${repo}...`);
  const verdict = evaluateOpusReviewGate({
    repo,
    sha,
    context,
    skipGate,
    actor,
    fetchCombinedStatus: (r, s) => defaultGhJson(['api', `/repos/${r}/commits/${s}/status`]),
    fetchAssociatedPulls: (r, s) => defaultGhJson(['api', `/repos/${r}/commits/${s}/pulls`]),
  });

  if (verdict.mode === 'skipped') {
    console.log(`::warning::${verdict.detail}`);
    appendStepSummary(`### ⚠️ Opus 5.5 Review Gate Skipped\n- **Commit**: \`${sha}\`\n- **Actor**: \`${actor}\`\n- **Detail**: ${verdict.detail}`);
    return;
  }

  if (verdict.allowed) {
    console.log(`Opus Review Gate PASSED: ${verdict.detail}`);
    appendStepSummary(`### ✅ Opus 5.5 Review Gate Passed\n- **Commit**: \`${sha}\`\n- **Detail**: ${verdict.detail}`);
    return;
  }

  if (advisory) {
    console.log(`::warning::Opus review not passed (advisory, upload continues): ${verdict.detail}`);
    appendStepSummary(`### ⚠️ Opus 5.5 Review Not Passed (advisory)\n- **Commit**: \`${sha}\`\n- **Detail**: ${verdict.detail}`);
    return;
  }

  console.error(`::error::TestFlight upload blocked: ${verdict.detail}`);
  appendStepSummary(`### ⛔ Opus 5.5 Review Gate Blocked\n- **Commit**: \`${sha}\`\n- **Detail**: ${verdict.detail}`);
  process.exit(1);
}

try {
  main();
} catch (err) {
  console.error(`verify_opus_review_gate failed: ${err.message}`);
  process.exit(1);
}
