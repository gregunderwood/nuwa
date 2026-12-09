# shellcheck shell=bash
# Sourced by an app's smoke check script. Needs SITE_DOMAIN and HOST_PUBLIC_IP.

# --resolve pins the domain to this host, so DNS caches cannot skew the result.
fetch_from_host() {
  curl -s --max-time 15 \
    --resolve "$SITE_DOMAIN:80:$HOST_PUBLIC_IP" --resolve "$SITE_DOMAIN:443:$HOST_PUBLIC_IP" "$@"
}

expect_status() {
  local expected_status=$1 url=$2 actual_status
  actual_status=$(fetch_from_host -o /dev/null -w '%{http_code}' "$url")
  echo "$actual_status $url"
  [ "$actual_status" = "$expected_status" ] || { echo "expected $expected_status"; return 1; }
}

expect_header() {
  local url=$1 header_pattern=$2
  fetch_from_host -o /dev/null -D - "$url" | grep -qi "$header_pattern" ||
    { echo "$url has no header matching $header_pattern"; return 1; }
}
