# GitHub Federation

Gives a workflow a short-lived GitHub token without a stored secret. The action sends the workflow's
OIDC identity token to Solace's [Octo STS](https://github.com/octo-sts/app) service, which checks it
against a trust policy and returns a GitHub App installation token with only the permissions that
policy grants. The token is revoked when the job ends.

## Usage

```yaml
permissions:
  id-token: write # Needed to get the identity token.

steps:
  - uses: SolaceDev/solace-public-workflows/github-federation@<commit-sha> # <version>
    id: gh
    with:
      org: SolaceDev
      identity: solacedev-sami-deploy

  - run: gh release download -R SolaceDev/solace-agent-mesh-go --pattern 'sam-cli*'
    env:
      GH_TOKEN: ${{ steps.gh.outputs.token }}
```

Pin the action to a full commit SHA and keep the version as a trailing comment.

## Inputs

| Input | Required | Default | Description |
|---|---|---|---|
| `org` | Yes | | The GitHub organization to request access to: `SolaceDev`, `SolaceLabs`, `SolaceTechCOE` or `SolaceProducts`. The trust policy names the repositories. |
| `identity` | Yes | | The name of the trust policy to use, as published for that organization. Lowercase letters, digits and hyphens, 2 to 63 characters. |
| `environment` | No | `prod` | The Octo STS instance: `prod` or `staging`. Use `staging` only to test a change to the service itself. |

## Outputs

| Output | Description |
|---|---|
| `token` | The GitHub token. It is masked in the logs and revoked by the post step of the job. |

## What a caller needs

- `permissions: id-token: write` on the job.
- A trust policy for the identity that matches the workflow's claims (repository, ref, workflow).
  The action prints the claims of the identity token in a log group, which is what to compare a
  policy against when an exchange is refused.

When no token is issued, the step ends with a link to the
[troubleshooting page](https://sol-jira.atlassian.net/wiki/spaces/DevOps/pages/7078051846)
(Solace-internal), which lists the reasons and the fix for each.

## Fork of `octo-sts/action`

This is a copy of [`octo-sts/action`](https://github.com/octo-sts/action) v1.1.1
(`f603d3be9d8dd9871a265776e625a27b00effe05`, Apache-2.0), changed as follows:

| Upstream | Here | Why |
|---|---|---|
| `domain` input, default `octo-sts.dev` | No `domain` input. `environment` picks one of two fixed hosts | A workflow that forgets or mistypes `domain` would send its identity token to someone else's service |
| `scope` input, an org or `org/repo` | `org` input, one of four organizations | Solace's service serves organization policies only |
| `identity` passed through | `identity` must match `^[a-z0-9][a-z0-9-]{1,62}$` | Both inputs go into the request URL, so nothing else may reach it |
| Errors end the step with the error only | Every failure also prints a link to Solace's troubleshooting page (`fail`) | octo-sts does not say which claim was refused, so the caller needs to know where to look |

`post.js` is unchanged. In `index.js` only the input handling (`resolveInputs`) and the failure
exits (`fail`) differ; the exchange, retry, masking and output code is upstream's.

To take an upstream change, compare `index.js` and `post.js` with the new upstream release, apply
the change by hand, and update the version and commit in the file headers and in this section.

## Tests

```bash
cd github-federation && node --test
```

The tests cover the input checks and the token parsing. They do not call the service.
