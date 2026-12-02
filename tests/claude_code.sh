#!/usr/bin/env bash
# Offline regression tests: bash tests/claude_code.sh (requires jq).
set -eu

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
export CC_TEST_DIR="$test_dir"
export CC_TEST_REAL_DATE
CC_TEST_REAL_DATE=$(command -v date)
export TMUX_POWERLINE_DIR_HOME="$repo"
export TMUX_POWERLINE_DIR_LIB="$repo/lib"
export TMUX_POWERLINE_SEG_CLAUDE_CODE_CREDENTIALS_FILE="$test_dir/credentials.json"
export TMUX_POWERLINE_SEG_CLAUDE_CODE_SYMBOL=CC
export TMUX_POWERLINE_SEG_CLAUDE_CODE_SHOW_SESSION_TIME=yes
export TMUX_POWERLINE_SEG_CLAUDE_CODE_SHOW_WEEKLY_TIME=yes
mkdir -p "$test_dir/bin"
export PATH="$test_dir/bin:$PATH"

printf '%s\n' '{"claudeAiOauth":{"accessToken":"test-token"}}' >"$test_dir/credentials.json"

# Pin "now" to 2026-12-02T12:00:00Z; everything else goes to the real date.
cat >"$test_dir/bin/date" <<'SH'
#!/usr/bin/env bash
if [ "$1" = +%s ]; then
	printf '%s\n' "${CC_TEST_NOW:-1796212800}"
else
	exec "$CC_TEST_REAL_DATE" "$@"
fi
SH
chmod +x "$test_dir/bin/date"

# Serve the canned usage body and record each request's arguments.
cat >"$test_dir/bin/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CC_TEST_DIR/requests"
cat "$CC_TEST_DIR/body"
SH
chmod +x "$test_dir/bin/curl"

passed=0
fail() {
	printf 'not ok - %s\n' "$1" >&2
	exit 1
}
assert_equal() { [ "$1" = "$2" ] || fail "expected <$2>, got <$1>"; }
pass() {
	passed=$((passed + 1))
	printf 'ok %s - %s\n' "$passed" "$1"
}

# Fresh temporary dir per case, so no cache leaks between cases.
reset_case() {
	export TMUX_POWERLINE_DIR_TEMPORARY="$test_dir/tmp.$passed"
	rm -rf "$TMUX_POWERLINE_DIR_TEMPORARY"
	mkdir -p "$TMUX_POWERLINE_DIR_TEMPORARY"
	rm -f "$test_dir/requests"
}
# Seed an expired cache, as left behind by an earlier refresh.
stale_cache() {
	printf '%s\n' "$1" >"$TMUX_POWERLINE_DIR_TEMPORARY/claude_code_limits.stat"
	touch -t 200001010000 "$TMUX_POWERLINE_DIR_TEMPORARY/claude_code_limits.stat"
}
body() { printf '%s\n' "$1" >"$test_dir/body"; }
render() {
	# shellcheck disable=SC1091
	bash -c 'source "$TMUX_POWERLINE_DIR_HOME/config/shell.sh"; source "$TMUX_POWERLINE_DIR_LIB/util.sh"; source "$TMUX_POWERLINE_DIR_HOME/segments/claude_code.sh"; run_segment'
}

# Trimmed from a real response: no 5-hour window open, so five_hour is null and
# limits[] carries only the weekly rows.
body_no_session='{
	"five_hour": null,
	"seven_day": {"utilization": 0.0, "resets_at": "2026-12-09T08:59:59.681613+00:00"},
	"limits": [
		{"kind": "weekly_all", "group": "weekly", "percent": 0, "percent_precise": 0.0, "severity": "normal", "resets_at": "2026-12-09T08:59:59.681613+00:00", "scope": null, "is_active": true},
		{"kind": "weekly_scoped", "group": "weekly", "percent": 0, "percent_precise": 0.0, "severity": "normal", "resets_at": "2026-12-09T09:00:00+00:00", "scope": {"model": {"id": null, "display_name": "Fable"}, "surface": null}, "is_active": false}
	]
}'

reset_case
body "$body_no_session"
stale_cache '64% 1:23 | 88% 0d5h'
assert_equal "$(render)" 'CC 0% 6d20h'
pass 'a missing session meter is omitted, and does not pin the stale cache'

reset_case
body '{
	"five_hour": {"utilization": 1.0, "resets_at": "2026-12-02T13:00:00Z"},
	"seven_day": {"utilization": 2.0, "resets_at": "2026-12-03T09:00:00Z"},
	"limits": [
		{"kind": "session", "group": "session", "percent": 42, "percent_precise": 42.7, "resets_at": "2026-12-02T15:00:00Z", "is_active": false},
		{"kind": "weekly_scoped", "group": "weekly", "percent": 90, "resets_at": "2026-12-09T09:00:00Z", "is_active": true},
		{"kind": "weekly_all", "group": "weekly", "percent": 1, "percent_precise": 0.6, "resets_at": "2026-12-09T09:00:00Z", "is_active": false}
	]
}'
assert_equal "$(render)" 'CC 42% 3:00 | 1% 6d21h'
pass 'limits[] rows win over the legacy objects, by kind, using the whole-number percent'

reset_case
body '{"five_hour": {"utilization": 33.3, "resets_at": "2026-12-02T15:00:00Z"}, "seven_day": {"utilization": 55, "resets_at": "2026-12-09T09:00:00Z"}}'
assert_equal "$(render)" 'CC 33% 3:00 | 55% 6d21h'
pass 'a reply without limits[] falls back to five_hour/seven_day'

reset_case
body '{"five_hour": null, "seven_day": {"utilization": 55, "resets_at": "2026-12-09T09:00:00Z"}}'
assert_equal "$(render)" 'CC 55% 6d21h'
pass 'a null legacy five_hour is omitted too'

reset_case
body '{"five_hour": null, "seven_day": null, "limits": []}'
assert_equal "$(render)" ''
pass 'a reply with no meters at all renders nothing'

for bad in '{"type": "error", "error": {"type": "rate_limit_error"}}' 'not json' ''; do
	reset_case
	body "$bad"
	stale_cache '12% 1:00 | 34% 2d3h'
	assert_equal "$(render)" 'CC 12% 1:00 | 34% 2d3h'
done
pass 'error, garbage and empty replies keep the cached value'

# The backoff is measured against the cache file's real mtime, so run on the
# real clock here (CC_TEST_NOW) and step it past UPDATE_INTERVAL by hand.
requests() { if [ -f "$test_dir/requests" ]; then wc -l <"$test_dir/requests" | tr -d ' '; else echo 0; fi; }
real_now=$("$CC_TEST_REAL_DATE" +%s)
for cached in yes no; do
	reset_case
	body '{"type": "error", "error": {"type": "rate_limit_error"}}'
	[ "$cached" = yes ] && stale_cache '12% 1:00 | 34% 2d3h'
	export CC_TEST_NOW=$real_now
	render >/dev/null
	render >/dev/null
	assert_equal "$(requests)" 1
	export CC_TEST_NOW=$((real_now + 301))
	render >/dev/null
	assert_equal "$(requests)" 2
	unset CC_TEST_NOW
done
pass 'a failed fetch backs off for UPDATE_INTERVAL instead of retrying every redraw'

reset_case
body "$body_no_session"
render >/dev/null
grep -F -- 'https://api.anthropic.com/api/oauth/usage' "$test_dir/requests" >/dev/null || fail 'usage endpoint not requested'
grep -F -- 'Authorization: Bearer test-token' "$test_dir/requests" >/dev/null || fail 'token not sent'
grep -F -- 'anthropic-beta: oauth-2025-04-20' "$test_dir/requests" >/dev/null || fail 'oauth beta header not sent'
pass 'requests the usage endpoint with the OAuth token and beta header'

printf '%s\n' "$passed tests passed"
