// Copyright 2024 Chainguard, Inc.
// SPDX-License-Identifier: Apache-2.0
//
// Forked from octo-sts/action v1.1.1 (f603d3be9d8dd9871a265776e625a27b00effe05).
// Changed by Solace: the Octo STS instance is fixed to Solace's own (there is no domain input), the
// scope is one of Solace's GitHub organizations, and the inputs are checked before any token is
// requested. README.md lists the differences.

// The only instances this action talks to. A caller picks one by name and can never name a host,
// so a workflow cannot send its OIDC token anywhere else.
const DOMAINS = {
    prod: 'octo-sts.mymaas.net',
    staging: 'octo-sts-staging.mymaas.net',
};
const ORGS = ['SolaceDev', 'SolaceLabs', 'SolaceTechCOE', 'SolaceProducts'];
const IDENTITY = /^[a-z0-9][a-z0-9-]{1,62}$/;
// Solace-internal page: the reasons a token is refused and the fix for each.
const TROUBLESHOOTING = 'https://sol-jira.atlassian.net/wiki/spaces/DevOps/pages/7078051846';

/**
 * Reports why no token was issued, points at the troubleshooting page and ends the step.
 * @param {string} message - The reason, as one or more lines (only the first becomes the annotation)
 */
function fail(message) {
    console.log(`::error::${message}`);
    console.log(`::error::No GitHub token was issued. The common reasons and the fix for each: ${TROUBLESHOOTING}`);
    process.exit(1);
}

/**
 * Checks the action's inputs and turns them into the scope, identity and domain of the exchange.
 * org and identity go into the request URL unescaped, so nothing outside these patterns may pass.
 * @param {Object} env - The process environment (INPUT_ORG, INPUT_IDENTITY, INPUT_ENVIRONMENT)
 * @returns {{scope: string, identity: string, domain: string}}
 * @throws {Error} If an input is missing or not allowed (the value is quoted, so it cannot start a log command)
 */
function resolveInputs(env) {
    const org = env.INPUT_ORG || '';
    const identity = env.INPUT_IDENTITY || '';
    const environment = env.INPUT_ENVIRONMENT || 'prod';

    if (!ORGS.includes(org)) {
        throw new Error(`Invalid 'org' input ${JSON.stringify(org)}; must be one of ${ORGS.join(', ')}`);
    }
    if (!IDENTITY.test(identity)) {
        throw new Error(`Invalid 'identity' input ${JSON.stringify(identity)}; must match ${IDENTITY}`);
    }
    // hasOwn: 'constructor' and the like are not environments.
    if (!Object.hasOwn(DOMAINS, environment)) {
        throw new Error(`Invalid 'environment' input ${JSON.stringify(environment)}; must be one of ${Object.keys(DOMAINS).join(', ')}`);
    }
    return { scope: org, identity, domain: DOMAINS[environment] };
}

/**
 * Parses JWT token and extracts claims from the payload
 * @param {string} token - The JWT token to parse
 * @returns {Object} The parsed claims object
 * @throws {Error} If the token is invalid or cannot be parsed (without including token data)
 */
function parseJwtClaims(token) {
    if (!token) {
        throw new Error('Token value is missing');
    }
    const tokenParts = token.split('.');
    if (tokenParts.length !== 3) {
        throw new Error(`Invalid JWT structure: expected 3 parts, got ${tokenParts.length}`);
    }
    // Decode the payload (second part of JWT)
    let payload;
    try {
        payload = Buffer.from(tokenParts[1], 'base64url').toString('utf8');
    } catch (decodeErr) {
        // Don't include the token or decoded data in error message
        throw new Error('Failed to decode token payload: invalid base64url encoding');
    }

    let claims;
    try {
        claims = JSON.parse(payload);
    } catch (parseErr) {
        // Don't include the payload data in error message
        throw new Error('Failed to parse token payload: invalid JSON');
    }

    return claims;
}

async function fetchWithRetry(url, options = {}, retries = 3, initialDelay = 1000) {
    let attempt = 1;
    const maxAttempts = retries + 1;
    while (retries > 0) {
        try {
            const response = await fetch(url, options);
            if (!response.ok) {
                const errorBody = await response.text();
                throw new Error(`HTTP error! status: ${response.status}, body: ${errorBody}`);
            }
            return response;
        } catch (error) {
            console.warn(`Attempt ${attempt} failed for URL: ${url}. Error: ${error.message}`);
            const jitter = Math.floor(Math.random() * 5000);
            const delay = Math.min(2 ** attempt * initialDelay + jitter, 10000); // Limit max delay to 10 seconds
            await new Promise(resolve => setTimeout(resolve, delay));
            attempt++;
            retries--;
        }
    }
    throw new Error(`Fetch failed after ${maxAttempts} attempts for URL: ${url}.`);
}

// Only run main code if this script is executed directly (not required for testing)
if (require.main === module) {
    const actionsToken = process.env.ACTIONS_ID_TOKEN_REQUEST_TOKEN;
    const actionsUrl = process.env.ACTIONS_ID_TOKEN_REQUEST_URL;

    if (!actionsToken || !actionsUrl) {
        fail(`Missing required environment variables; have you set 'id-token: write' in your workflow permissions?`);
    }

    let scope, identity, domain;
    try {
        ({ scope, identity, domain } = resolveInputs(process.env));
    } catch (err) {
        fail(err.message);
    }

    (async function main() {
    // You can use await inside this function block
    try {
        // First fetch to get the GitHub Actions OIDC for the audience we need.
        const res = await fetchWithRetry(`${actionsUrl}&audience=${domain}`, { headers: { 'Authorization': `Bearer ${actionsToken}` } }, 5);
        if (!res.ok) {
            const errorText = await res.text();
            throw new Error(`GitHub Actions OIDC fetch failed: ${errorText}`);
        }
        const json = await res.json();

        // Decode and print OIDC token claims for debugging
        try {
            const claims = parseJwtClaims(json.value);
            console.log('::group::OIDC Token Claims');
            console.log(JSON.stringify(claims, null, 2));
            console.log('::endgroup::');
        } catch (decodeErr) {
            console.log(`::error::Invalid OIDC token: ${decodeErr.message}`);
            throw new Error(`Failed to decode OIDC token: ${decodeErr.message}`);
        }

        // Now fetch the token from OctoSTS
        const scopes = [scope];
        // Pass scopes as a comma-separated string in the URL
        const scopesParam = scopes.join(',');
        const res2 = await fetchWithRetry(`https://${domain}/sts/exchange?scope=${scope}&scopes=${scopesParam}&identity=${identity}`, { headers: { 'Authorization': `Bearer ${json.value}` } });
        if (!res2.ok) {
            const errorText = await res2.text();
            throw new Error(`OctoSTS fetch failed: ${errorText}`);
        }
        const json2 = await res2.json();

        if (!json2.token) { fail(json2.message); }
        const tok = json2.token;

        const crypto = require('crypto');
        const tokHash = crypto.createHash('sha256').update(tok).digest('hex');
        console.log(`Token hash: ${tokHash}`);

        console.log(`::add-mask::${tok}`);
        const fs = require('fs');
        fs.appendFile(process.env.GITHUB_OUTPUT, `token=${tok}`, function (err) { if (err) throw err; }); // Write the output.
        fs.appendFile(process.env.GITHUB_STATE, `token=${tok}`, function (err) { if (err) throw err; }); // Write the state, so the post job can delete the token.
    } catch (err) {
        fail(err.stack);
    }
    })();
}

// Export for testing
module.exports = { parseJwtClaims, resolveInputs };
