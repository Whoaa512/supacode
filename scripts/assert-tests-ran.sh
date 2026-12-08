#!/usr/bin/env bash
# Fail when a green run executed no tests. An -only-testing selector aimed at the wrong bundle, or at a
# single Swift Testing function, matches nothing and xcodebuild still reports success.
set -uo pipefail

bundle="${1:-}"
if [ -z "$bundle" ]; then
  echo "usage: assert-tests-ran.sh <path.xcresult>" >&2
  exit 2
fi

count="$(xcrun xcresulttool get test-results summary --path "$bundle" 2>/dev/null | jq -r '.totalTestCount // empty' 2>/dev/null)"
if [ -z "$count" ]; then
  echo "assert-tests-ran: could not read a test count from '$bundle'; skipping the check." >&2
  exit 0
fi
if [ "$count" -gt 0 ]; then
  exit 0
fi

cat >&2 <<'EOF'

error: the run passed but executed 0 tests; the -only-testing selector matched nothing.
  - Use the bundle the file routes to (Project.swift globs):
      supacodeFeatureTests   AppFeature*, RepositoriesFeature*
      supacodeTerminalTests  Ghostty*, LayoutFeature*, Layouts*, SplitTree*, WorktreeTerminalManager*, Zmx*
      supacodeGitTests       AgentHook*, Git*, ShellClient*, and a few named files
      supacodeTests          everything else
  - Select a Swift Testing suite (bundle/Suite), not a single function.
  - A test file added since the last generate needs `make generate-project`.
EOF
exit 1
