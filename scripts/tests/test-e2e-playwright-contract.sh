#!/usr/bin/env bash
# Static contract for the Playwright half of e2e-dde.yml and e2e-docker.yml,
# which have no runtime self-test in this repo:
#
# - pnpm and Bun are set up before Node.js and before anything that calls the
#   package manager. setup-node with `cache: pnpm` used to run first and failed
#   with "Unable to locate executable file: pnpm".
# - setup-node gets no `cache:` input. It does not support bun; dependencies
#   are cached through actions/cache, as in ci-js.yml.
# - every `case "$PM"` block ends in a `*)` branch that exits non-zero, so a
#   typo in `package-manager` fails the job instead of skipping install and
#   tests with exit 0.
# - `Validate package-manager` runs right after the checkout, so a typo fails
#   before the Compose stack or the dde project starts.
# - the browser install and the test run call `set -f` before word-splitting
#   their caller value, so a `*` in it is passed through, not globbed.
# - the cache key hashes lockfiles from playwright-directory up to the checkout
#   root, so a workspace lockfile at the repo root counts.
# - `node-version` defaults to the same even (LTS) major in both workflows, at
#   least 24; Node 20 reached end of life on 2026-04-30.
#
# Run: scripts/tests/test-e2e-playwright-contract.sh
# WORKFLOW_DIR overrides .github/workflows, e.g. to check an old revision.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REPO/.github/workflows}"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

command -v python3 >/dev/null 2>&1 || fail "python3 required to parse the workflow YAML"

check() {
  local file="$1" job="$2" workflow errors counts
  workflow="$WORKFLOW_DIR/$file"
  [ -f "$workflow" ] || fail "$workflow not found"

  errors="$(
    python3 - "$workflow" "$job" <<'PY'
import re, sys, yaml

doc = yaml.safe_load(open(sys.argv[1]))
steps = doc["jobs"][sys.argv[2]]["steps"]
# PyYAML reads the `on:` key as boolean True.
inputs = (doc.get("on") or doc.get(True))["workflow_call"]["inputs"]
names = [s.get("name", "") for s in steps]

def index(name):
    if name not in names:
        print(f"step `{name}` not found")
        return None
    return names.index(name)

validate = index("Validate package-manager")
if validate is not None:
    for s in steps[:validate]:
        if "actions/checkout@" not in s.get("uses", ""):
            print(f"`{s.get('name')}` runs before `Validate package-manager`")

node = index("Setup Node.js")
for pm in ("Setup pnpm", "Setup Bun"):
    i = index(pm)
    if None not in (i, node) and i > node:
        print(f"`{pm}` runs after `Setup Node.js`")

if node is not None and "cache" in (steps[node].get("with") or {}):
    print("`Setup Node.js` sets `cache:`; cache through actions/cache instead")

case_blocks = 0
for step in steps:
    run = step.get("run", "")
    for block in re.findall(r'case "\$PM" in(.*?)\besac\b', run, re.S):
        case_blocks += 1
        default = re.search(r"^\s*\*\)(.*?);;", block, re.S | re.M)
        if not default or "exit 1" not in default.group(1):
            print(f"`{step.get('name')}`: case \"$PM\" has no `*)` branch that exits 1")

# Validate package-manager, cache directory, install, run tests.
if case_blocks < 4:
    print(f"expected at least 4 case \"$PM\" blocks, found {case_blocks}")

for name in ("Install Playwright browsers", "Run Playwright tests"):
    i = index(name)
    if i is not None and not re.search(r"^\s*set -f\b", steps[i].get("run", ""), re.M):
        print(f"`{name}` word-splits its input without `set -f`")

i = index("Get cache directory")
if i is not None:
    run = steps[i].get("run", "")
    if "GITHUB_WORKSPACE" not in run or "dirname" not in run:
        print("`Get cache directory` does not hash lockfiles up to the checkout root")

node = str(inputs.get("node-version", {}).get("default", ""))
print(f"#node {node}")
if not node.isdigit() or int(node) % 2 or int(node) < 24:
    print(f"`node-version` default {node!r} is not a supported LTS major (even, >= 24)")

print(f"#counts {case_blocks} case blocks")
PY
  )" || fail "could not parse $file"

  counts="$(printf '%s\n' "$errors" | sed -n 's/^#counts //p')"
  node="$(printf '%s\n' "$errors" | sed -n 's/^#node //p')"
  errors="$(printf '%s\n' "$errors" | grep -v -e '^#counts ' -e '^#node ' || true)"

  # Emitted unconditionally, so its absence means the parser died early.
  [ -n "$counts" ] || fail "the $file parser did not run to completion"

  if [ -n "$errors" ]; then
    echo "$errors" >&2
    fail "$file breaks its package-manager contract"
  fi

  echo "PASS: $file package-manager contract holds ($counts)"
  NODE_DEFAULTS="${NODE_DEFAULTS:-} $node"
}

check e2e-dde.yml e2e-dde
check e2e-docker.yml e2e-docker

# shellcheck disable=SC2086 # split the collected defaults
set -- $NODE_DEFAULTS
[ "$1" = "$2" ] || fail "node-version defaults differ: e2e-dde.yml $1, e2e-docker.yml $2"
echo "PASS: both workflows default node-version to $1"
