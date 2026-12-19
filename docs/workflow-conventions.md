# Workflow conventions

Reference for anyone adding or changing a reusable workflow or composite action
in this repo. Read it before touching the `runner` input, concurrency, path
filters or the dde actions.

## Runner input

```yaml
inputs:
  runner:
    type: string
    required: false
    default: 'ubuntu-latest'
    description: >-
      Single runner label for all jobs in this workflow (e.g.
      `ubuntu-latest`, `self-hosted`). Runner groups and multi-label
      selectors are not supported.
```

Every `runs-on:` reads `${{ inputs.runner }}`. `runs-on` sits in the called
workflow and a caller cannot override it, so without this input no consumer
reaches a self-hosted runner.

- **Single label only.** The input is interpolated as one string. The sequence
  form (`[self-hosted, linux, x64]`) and the `group:` form need `fromJSON()`. A
  runner-group name is matched as a label no runner carries, and the job waits
  until it times out instead of failing.
- **Workflow-wide.** One label for all jobs of a reusable. Add a second input
  only once a consumer needs per-job routing.
- **Platform constraints** go into the `runner` description, since the input
  removed the structural `ubuntu-latest` guarantee.

## Concurrency inputs

```yaml
inputs:
  cancel-in-progress:
    type: boolean
    required: false
    default: <per-workflow-default> # CI/security/e2e: true; deploy/release/ops: false
    description: Cancel in-progress runs in the same group.
  concurrency-suffix:
    type: string
    required: false
    default: ''
    description: Suffix appended as `-<suffix>` to the concurrency group.
```

```yaml
concurrency:
  group: >-
    <base-group>${{
      inputs.concurrency-suffix != '' && format('-{0}', inputs.concurrency-suffix) || ''
    }}
  cancel-in-progress: ${{ inputs.cancel-in-progress }}
```

| Category             | Default `cancel-in-progress` | Override when                                                                                          |
| -------------------- | ---------------------------- | ------------------------------------------------------------------------------------------------------ |
| CI, Security, E2E    | `true`                       | every matrix leg must finish (e.g. compliance reports)                                                 |
| Deploy, Release, Ops | `false`                      | drift or scan runs where the latest invocation supersedes the older                                    |
| AI                   | per workflow                 | `ai-claude-review.yml` defaults to `true`, `ai-claude.yml` to `false`; a new `ai-*.yml` states its own |

`concurrency-suffix` is for a caller that invokes the same reusable from
several modes or matrix legs that must run in parallel, e.g.
`concurrency-suffix: drift` beside a deploy job calling `deploy-terraform.yml`.

### Base group

- **Caller-isolated**: `${{ github.workflow }}-${{ github.ref }}`. Under
  `workflow_call`, `github.workflow` is the caller's name, so each caller gets
  its own group. Default for new reusables.
- **Resource-locked**: built from inputs, e.g.
  `${{ inputs.project-name }}-terraform-${{ inputs.environment }}` in
  `deploy-terraform.yml` or `${{ inputs.project-name }}-${{ inputs.environment }}`
  in `ops-drift-issue.yml`. Use it when the workflow guards a shared resource
  (Terraform state, an issue list) that must serialise across all callers.

### Why the reusable owns it

A consumer that wraps a reusable in its own `concurrency:` block for the same
scope puts two limiters in series. That caused queue pile-ups and surprise
cancellations. The consumer picks policy through the two inputs instead.

## Required checks and path filters

A workflow-level `paths` / `paths-ignore` under `on.pull_request` skips the
whole workflow on a match. If that workflow provides a required check, the
check never reports and the PR stays `BLOCKED`.

Every repo has exactly one required check, `All Checks Passed`, an inline job
in the caller's PR workflow. A job from a reusable would report as
`<caller job> / <job>`, so the name would differ per repo. The ruleset pins the
context with `integration_id: 15368` (GitHub Actions).

```yaml
all-checks:
  name: All Checks Passed
  if: always()
  needs: [ci, plan] # every job except the Claude review; omit if none
  runs-on: ubuntu-latest
  timeout-minutes: 15
  steps:
    - uses: actions/checkout@<sha> # v7.0.1
      with: { fetch-depth: 0, persist-credentials: false }
    - if: always()
      uses: sbaerlocher/.github/.github/actions/secret-scan@<date>
    - if: always()
      uses: sbaerlocher/.github/.github/actions/needs-gate@<date>
      with:
        needs: ${{ toJSON(needs) }}
```

- `secret-scan` runs Gitleaks, TruffleHog and the key-pattern greps as steps,
  so no separate secret-scan job is needed.
- `needs-gate` fails when any needed job ended other than `success` or
  `skipped`. A job skipped by its own `if:` passes. A job skipped because its
  dependency failed passes too, but that dependency fails the gate, so every
  job except the Claude review must be in `needs`.
- `if: always()` on the job and both action steps lets the gate report, and
  fail, when a needed job failed or the run was cancelled. With the default
  step condition a cancelled run would skip every step and report green.
- The Claude review stays out of `needs`: its approval is the review itself.

To save CI on docs-only PRs, filter inside the expensive job: a first step
diffs base against head (`git diff --name-only`) and ends the job early. A
separate `changes` job costs a billed minute on every run.

`test-*.yml` self-tests keep their workflow-level `paths:` and are never
required checks.

## dde actions

`setup-dde` downloads the dde binary from
[`whatwedo/dde`](https://github.com/whatwedo/dde) releases, verifies it against
`checksums.txt`, and optionally installs `mkcert` and runs
`dde system:install` as the runner user. dde escalates with passwordless sudo
per step. Wrapping the whole call in `sudo` leaves `~/.dde/data/` root-owned
and breaks the following unprivileged `dde project:*` calls.

`project` wraps `setup-dde` plus one `dde project:<command>` (default `up`).
`system-install`, `pre-pull-images` and `wait-url` apply only to `up` and are
ignored otherwise, so callers pass them unconditionally. Its `Validate inputs`
step checks every input that needs no download (command format,
`working-directory`, `.dde/config.yml`, `wait-timeout`) before `setup-dde`
runs.

Composite actions have no `post:` hook. Cleanup is an explicit `if: always()`
step in the consumer, usually `project` with `command: down`.

`test-actions-dde.yml` covers `setup-dde` directly in its `smoke-setup-dde`
matrix. Its `smoke-project-*` fail-fast jobs assert that dde is not on `PATH`,
proving the validation ran before `setup-dde`. `smoke-project-nested-setup`
passes validation and reaches the tagged `setup-dde` via the full path, so a
`setup-dde` change is validated through `project` only after the next date
tag. The Playwright half of `e2e-dde.yml` and `e2e-docker.yml` has no
runtime self-test; `scripts/tests/test-e2e-playwright-contract.sh` checks
the setup order, the package-manager branches, `set -f` before word-splitting
caller values, the lockfile walk of the cache key and the `node-version`
default of both statically.
