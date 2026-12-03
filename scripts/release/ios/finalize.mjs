#!/usr/bin/env node
// Keep in step with scripts/release/flutter/finalize.mjs, the template this
// module ports to the iOS mirror
//
// Decides what the summary job does to the draft release once the run is
// over. A wrong mark puts a false public label on a release, so every
// uncertainty resolves to doing nothing
//
// Unlike Flutter, a failed or cancelled publish is marked too. Flutter can't
// tell from pub.dev whether a half-finished publish shipped, but the mirror
// answers that directly: a published release X.Y.Z exists there or it doesn't
import { realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const MIRROR = 'coproducthq/coproduct-ios-sdk';
const STABLE = /^\d+\.\d+\.\d+$/;
const CHECKS = 3;
const LOOKUP_TIMEOUT_MS = 15000;

/**
 * Returns 'mark-not-published' or 'none'. mirrorChecks holds one of
 * 'absent', 'present', or 'error' per mirror lookup
 */
export function finalizeAction({ mode, needs, mirrorChecks }) {
  if (mode !== 'release') return 'none';
  // Failure, cancelled, skipped, and abandoned all count, because the mirror
  // lookups below decide whether anything shipped
  const result = needs?.publish?.result;
  if (typeof result !== 'string' || result === 'success') return 'none';
  if (!Array.isArray(mirrorChecks) || mirrorChecks.length !== CHECKS) return 'none';
  return mirrorChecks.every((check) => check === 'absent') ? 'mark-not-published' : 'none';
}

// GET /releases/tags/{tag} never returns a draft, so a 200 naming the tag is
// a published release. Only a 404 counts as absent, and anything else,
// including a 200 with an unexpected body, is an error
export async function mirrorPresence({ base, token, version }) {
  try {
    const response = await fetch(`${base}/repos/${MIRROR}/releases/tags/${version}`, {
      headers: {
        accept: 'application/vnd.github+json',
        authorization: `Bearer ${token}`,
        'x-github-api-version': '2022-11-28',
      },
      signal: AbortSignal.timeout(LOOKUP_TIMEOUT_MS),
    });
    if (response.status === 404) return 'absent';
    if (response.status !== 200) return 'error';
    const release = JSON.parse(await response.text());
    return release?.tag_name === version && release.draft === false ? 'present' : 'error';
  } catch {
    return 'error';
  }
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const checkMs = () => Number(process.env.FINALIZE_CHECK_MS ?? 20000);

// Values can carry newlines, and each output line is read as key=value
const clean = (text) => String(text).replace(/[\x00-\x1f\x7f]/g, ' ');
// The workflow appends stdout to GITHUB_OUTPUT, which takes only key=value
// lines, and the runner reads workflow commands from stderr as well
const warn = (text) => console.error(`::warning::${clean(text)}`);

function parseNeeds(raw) {
  try {
    const needs = JSON.parse(raw ?? '');
    return needs !== null && typeof needs === 'object' && !Array.isArray(needs) ? needs : null;
  } catch {
    return null;
  }
}

async function decide(env) {
  const needs = parseNeeds(env.NEEDS);
  if (!needs) {
    warn('NEEDS is missing or unparseable, so nothing will be marked');
    return 'none';
  }
  // Settle the cheap conditions first so the mirror is only asked when it matters
  const preliminary = finalizeAction({ mode: env.MODE, needs, mirrorChecks: Array(CHECKS).fill('absent') });
  if (preliminary === 'none') return 'none';
  if (!env.GH_TOKEN || !STABLE.test(env.VERSION ?? '')) {
    warn('GH_TOKEN is missing or VERSION is not X.Y.Z, so nothing will be marked');
    return 'none';
  }
  const base = env.GITHUB_API_URL || 'https://api.github.com';
  const mirrorChecks = [];
  for (let i = 0; i < CHECKS; i++) {
    if (i > 0) await sleep(checkMs());
    mirrorChecks.push(await mirrorPresence({ base, token: env.GH_TOKEN, version: env.VERSION }));
  }
  if (mirrorChecks.includes('error')) {
    warn(`the mirror lookup for ${env.VERSION} gave an uncertain answer, so nothing will be marked`);
  }
  return finalizeAction({ mode: env.MODE, needs, mirrorChecks });
}

async function main() {
  let action = 'none';
  try {
    action = await decide(process.env);
  } catch (error) {
    warn(`${error?.message}, so nothing will be marked`);
  }
  console.log(`action=${action}`);
}

function isMain() {
  try {
    return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isMain()) await main();
