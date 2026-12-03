import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { finalizeAction } from './finalize.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const ABSENT = ['absent', 'absent', 'absent'];
const PRESENT = ['present', 'present', 'present'];
const RESULTS = ['success', 'failure', 'cancelled', 'skipped'];

const needsWith = (overrides = {}) => ({
  resolve: { result: 'success' },
  mode: { result: 'success' },
  build: { result: 'success' },
  publish: { result: 'failure' },
  ...overrides,
});

const act = (overrides = {}) =>
  finalizeAction({ mode: 'release', needs: needsWith(), mirrorChecks: ABSENT, ...overrides });

test('marks the release when publish failed and the mirror lacks the release', () => {
  assert.equal(act(), 'mark-not-published');
});

test('marks the release when publish was cancelled and the mirror lacks the release', () => {
  assert.equal(act({ needs: needsWith({ publish: { result: 'cancelled' } }) }), 'mark-not-published');
});

test('marks the release when publish was skipped after a build failure', () => {
  const needs = needsWith({ build: { result: 'failure' }, publish: { result: 'skipped' } });
  assert.equal(act({ needs }), 'mark-not-published');
});

test('marks the release when publish was abandoned', () => {
  assert.equal(act({ needs: needsWith({ publish: { result: 'abandoned' } }) }), 'mark-not-published');
});

test('does nothing when the mirror release exists', () => {
  for (const result of RESULTS) {
    const needs = needsWith({ publish: { result } });
    assert.equal(act({ needs, mirrorChecks: PRESENT }), 'none', result);
  }
});

test('does nothing when any mirror check found the release', () => {
  assert.equal(act({ mirrorChecks: ['absent', 'present', 'absent'] }), 'none');
});

test('does nothing when any mirror check was uncertain', () => {
  assert.equal(act({ mirrorChecks: ['absent', 'absent', 'error'] }), 'none');
});

test('does nothing without exactly three checks', () => {
  assert.equal(act({ mirrorChecks: ['absent', 'absent'] }), 'none');
  assert.equal(act({ mirrorChecks: ['absent', 'absent', 'absent', 'absent'] }), 'none');
  assert.equal(act({ mirrorChecks: [] }), 'none');
  assert.equal(act({ mirrorChecks: undefined }), 'none');
});

test('does nothing when publish succeeded', () => {
  assert.equal(act({ needs: needsWith({ publish: { result: 'success' } }) }), 'none');
});

test('does nothing when publish succeeded and later jobs failed', () => {
  const needs = needsWith({ publish: { result: 'success' }, confirm: { result: 'failure' }, 'release-docs': { result: 'failure' } });
  assert.equal(act({ needs }), 'none');
});

test('does nothing in checks mode', () => {
  for (const result of RESULTS) {
    assert.equal(act({ mode: 'checks', needs: needsWith({ publish: { result } }) }), 'none', result);
  }
});

test('does nothing when the publish job is missing from needs', () => {
  const needs = needsWith();
  delete needs.publish;
  assert.equal(act({ needs }), 'none');
});

test('does nothing when the publish result is not a string', () => {
  for (const publish of [{}, { result: null }, { result: 1 }, null]) {
    assert.equal(act({ needs: needsWith({ publish }) }), 'none', JSON.stringify(publish));
  }
});

const RELEASE = { tag_name: '1.2.0', name: '1.2.0', draft: false, prerelease: false };
const FOUND = { body: RELEASE };
const NOT_FOUND = { status: 404, body: { message: 'Not Found' } };

// Serves one scripted answer per request to the releases API
async function withApi(answers, fn) {
  const seen = [];
  const server = createServer((req, res) => {
    seen.push({ url: req.url, auth: req.headers.authorization, at: Date.now() });
    const { status = 200, body } = answers[Math.min(seen.length, answers.length) - 1];
    res.statusCode = status;
    res.setHeader('content-type', 'application/json');
    res.end(typeof body === 'string' ? body : JSON.stringify(body));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  try {
    return await fn(`http://127.0.0.1:${server.address().port}`, seen);
  } finally {
    server.close();
  }
}

// spawnSync would block the event loop the server needs, so this is async
function cli(base, env = {}) {
  return new Promise((resolve) => {
    const child = spawn('node', [join(here, 'finalize.mjs')], {
      env: {
        ...process.env,
        GITHUB_API_URL: base,
        FINALIZE_CHECK_MS: '50',
        MODE: 'release',
        NEEDS: JSON.stringify(needsWith()),
        GH_TOKEN: 'test-token',
        VERSION: '1.2.0',
        ...env,
      },
    });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => (stdout += d));
    child.stderr.on('data', (d) => (stderr += d));
    child.on('close', (status) => resolve({ status, stdout, stderr }));
  });
}

const actions = (r) => r.stdout.split('\n').filter((line) => line.startsWith('action='));
// The workflow appends stdout to GITHUB_OUTPUT, which rejects any line that
// is not key=value, so a warning goes to stderr, where the runner still reads
// workflow commands
const warned = (r) =>
  /^::warning::/m.test(r.stderr) && r.stdout.split('\n').filter(Boolean).every((line) => line.startsWith('action='));

test('cli prints mark-not-published after three spaced 404 answers', async () => {
  await withApi([NOT_FOUND], async (base, seen) => {
    const r = await cli(base);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(actions(r), ['action=mark-not-published']);
    assert.equal(seen.length, 3);
    assert.ok(seen.every((s) => s.url === '/repos/coproducthq/coproduct-ios-sdk/releases/tags/1.2.0'));
    assert.ok(seen.every((s) => s.auth === 'Bearer test-token'), 'every lookup sends GH_TOKEN');
    assert.ok(seen[1].at - seen[0].at >= 40, 'the second check waits');
    assert.ok(seen[2].at - seen[1].at >= 40, 'the third check waits');
  });
});

test('cli marks a cancelled publish when the mirror lacks the release', async () => {
  await withApi([NOT_FOUND], async (base) => {
    const r = await cli(base, { NEEDS: JSON.stringify(needsWith({ publish: { result: 'cancelled' } })) });
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(actions(r), ['action=mark-not-published']);
  });
});

test('cli prints none when the mirror release exists', async () => {
  await withApi([FOUND], async (base, seen) => {
    const r = await cli(base);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(actions(r), ['action=none']);
    assert.equal(seen.length, 3);
  });
});

test('cli prints none when one answer finds the release', async () => {
  await withApi([NOT_FOUND, FOUND, NOT_FOUND], async (base, seen) => {
    const r = await cli(base);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(actions(r), ['action=none']);
    assert.equal(seen.length, 3);
  });
});

test('a lookup error is unknown, not absent', async () => {
  for (const error of [{ status: 500, body: '' }, { status: 403, body: { message: 'rate limited' } }, { status: 401, body: '' }]) {
    await withApi([NOT_FOUND, NOT_FOUND, error], async (base, seen) => {
      const r = await cli(base);
      assert.equal(r.status, 0, r.stderr);
      assert.deepEqual(actions(r), ['action=none'], String(error.status));
      assert.ok(warned(r), `a ${error.status} prints a ::warning`);
      assert.equal(seen.length, 3);
    });
  }
});

test('a 200 that is not the published release is unknown, not present or absent', async () => {
  for (const body of ['not json', { ...RELEASE, tag_name: '1.2.1' }, { ...RELEASE, draft: true }, []]) {
    await withApi([NOT_FOUND, { body }, NOT_FOUND], async (base) => {
      const r = await cli(base);
      assert.equal(r.status, 0, r.stderr);
      assert.deepEqual(actions(r), ['action=none'], JSON.stringify(body));
      assert.ok(warned(r), JSON.stringify(body));
    });
  }
});

test('cli prints none with a warning when the API cannot be reached', async () => {
  const r = await cli('http://127.0.0.1:1');
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(actions(r), ['action=none']);
  assert.ok(warned(r));
});

test('cli prints none for a missing, unparseable, or non-object NEEDS', async () => {
  await withApi([NOT_FOUND], async (base, seen) => {
    for (const NEEDS of ['', 'not json', 'null', '[]', '"x"']) {
      const r = await cli(base, { NEEDS });
      assert.equal(r.status, 0, r.stderr);
      assert.deepEqual(actions(r), ['action=none'], `NEEDS=${NEEDS}`);
    }
    assert.equal(seen.length, 0);
  });
});

test('cli prints none without asking the mirror outside release mode', async () => {
  await withApi([NOT_FOUND], async (base, seen) => {
    const r = await cli(base, { MODE: 'checks' });
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(actions(r), ['action=none']);
    assert.equal(seen.length, 0);
  });
});

test('cli prints none without asking the mirror when publish succeeded', async () => {
  await withApi([NOT_FOUND], async (base, seen) => {
    const r = await cli(base, { NEEDS: JSON.stringify(needsWith({ publish: { result: 'success' } })) });
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(actions(r), ['action=none']);
    assert.equal(seen.length, 0);
  });
});

test('cli prints none when GH_TOKEN or VERSION is missing or VERSION is malformed', async () => {
  await withApi([NOT_FOUND], async (base, seen) => {
    for (const env of [{ GH_TOKEN: '' }, { VERSION: '' }, { VERSION: '1.2' }, { VERSION: '../1.2.0' }]) {
      const r = await cli(base, env);
      assert.equal(r.status, 0, r.stderr);
      assert.deepEqual(actions(r), ['action=none'], JSON.stringify(env));
      assert.ok(warned(r), JSON.stringify(env));
    }
    assert.equal(seen.length, 0);
  });
});
