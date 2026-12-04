// Run with: node --test
const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const { parseJwtClaims, resolveInputs } = require('./index');

function jwt(payload) {
    const part = (v) => Buffer.from(typeof v === 'string' ? v : JSON.stringify(v)).toString('base64url');
    return `${part({ alg: 'RS256' })}.${part(payload)}.signature`;
}

describe('parseJwtClaims', () => {
    it('returns the claims of a valid token', () => {
        const claims = { iss: 'https://token.actions.githubusercontent.com', sub: 'repo:o/r:ref:refs/heads/main' };
        assert.deepEqual(parseJwtClaims(jwt(claims)), claims);
    });

    it('rejects a missing token and a token without three parts', () => {
        assert.throws(() => parseJwtClaims(''), /Token value is missing/);
        assert.throws(() => parseJwtClaims('a.b'), /expected 3 parts, got 2/);
    });

    it('does not put the payload in the error', () => {
        const secret = 'not-json-secret-value';
        assert.throws(() => parseJwtClaims(jwt(secret)), (err) => !err.message.includes(secret));
    });
});

describe('resolveInputs', () => {
    const ok = { INPUT_ORG: 'SolaceDev', INPUT_IDENTITY: 'solacedev-sami-deploy' };

    it('uses production by default and the org as the scope', () => {
        assert.deepEqual(resolveInputs(ok), {
            scope: 'SolaceDev', identity: 'solacedev-sami-deploy', domain: 'octo-sts.mymaas.net',
        });
        // GitHub sets an input left empty to ''.
        assert.equal(resolveInputs({ ...ok, INPUT_ENVIRONMENT: '' }).domain, 'octo-sts.mymaas.net');
    });

    it('uses staging when asked', () => {
        assert.equal(resolveInputs({ ...ok, INPUT_ENVIRONMENT: 'staging' }).domain, 'octo-sts-staging.mymaas.net');
    });

    it('rejects an environment that is not ours, including a host name and object keys', () => {
        for (const environment of ['octo-sts.dev', 'evil.example.com', 'constructor', '__proto__', 'PROD']) {
            assert.throws(() => resolveInputs({ ...ok, INPUT_ENVIRONMENT: environment }), /Invalid 'environment'/);
        }
    });

    it('rejects an org outside the list, a repo scope and a missing org', () => {
        for (const org of ['octo-org', 'solacedev', 'SolaceDev/repo', 'SolaceDev&scopes=x', undefined]) {
            assert.throws(() => resolveInputs({ ...ok, INPUT_ORG: org }), /Invalid 'org'/);
        }
    });

    it('rejects an identity that could change the request', () => {
        for (const identity of ['a', 'Upper-Case', 'a&identity=b', 'a/b', '../x', 'a b', '-lead', 'x'.repeat(64), undefined]) {
            assert.throws(() => resolveInputs({ ...ok, INPUT_IDENTITY: identity }), /Invalid 'identity'/);
        }
    });

    it('quotes the rejected value so it cannot start a log command', () => {
        assert.throws(() => resolveInputs({ ...ok, INPUT_ORG: 'x\n::add-mask::y' }), (err) => !err.message.includes('\n'));
    });
});
