#!/bin/bash
# Run the test suite on a development machine or in CI. Nothing here touches an Unraid server.
#
#   tests/run.sh            static checks, then the full suite in a disposable Debian container (needs Docker)
#   tests/run.sh --static   static checks only: shellcheck, PHP syntax, page JavaScript, versions
#
# On a real server, run tests/smoke.sh instead (see AGENTS.md).
set -u
cd "$(dirname "$0")/.." || exit 2
P=source/pool-backup/usr/local/emhttp/plugins/pool-backup
status=0
step() { printf '\n== %s\n' "$1"; shift; if "$@"; then echo "   ok"; else echo "   FAILED"; status=1; fi; }

step "shellcheck"        shellcheck build.sh "$P/scripts/pool-backup" tests/*.sh .github/scripts/*.sh
if command -v php >/dev/null; then step "PHP syntax" php -l "$P/include/exec.php"; else echo; echo "== PHP syntax: skipped here (no php), runs in the container"; fi
step "page JavaScript"   node tests/page.test.js
step "versions agree"    .github/scripts/check-version.sh

if [ "${1:-}" != --static ]; then
  step "container suite (smoke test, notifications, config safety, run times, parity)" \
    docker run --rm --privileged -v "$PWD:/repo:ro" debian:trixie-slim bash /repo/tests/container.sh /repo
fi
echo; [ $status = 0 ] && echo "ALL PASSED" || echo "SOME CHECKS FAILED"
exit $status
