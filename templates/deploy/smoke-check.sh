#!/usr/bin/env bash
# Checks the live release from outside, over the real certificate.
set -euo pipefail
# shellcheck source=/dev/null
. "$SMOKE_CHECK_HELPERS"

expect_status 200 "https://$SITE_DOMAIN/"
expect_status 404 "https://$SITE_DOMAIN/no-such-page"
expect_status 308 "http://$SITE_DOMAIN/"
expect_status 200 "https://$SITE_DOMAIN/api/health"
expect_header "https://$SITE_DOMAIN/" '^strict-transport-security:'
