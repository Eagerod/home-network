#!/usr/bin/env bash
#
# Update Cloudflare CNAME records for the hostnames served by HTTPRoutes
# attached to the external gateway.
#
# Watches HTTPRoutes cluster-wide and, for every route attached to a Gateway
# named $GATEWAY_NAME, ensures a CNAME for each of its hostnames points at
# $CNAME_TARGET. Hostnames equal to $CNAME_TARGET (the apex domain) are
# skipped: the apex A record is managed by a-record-updater.sh.
set -eufo pipefail

SLACK_URL="https://slackbot.internal.aleemhaji.com/message"

# Cloudflare envs
: "${CF_API_TOKEN:?CF_API_TOKEN is required}"
: "${CF_ZONE_ID:?CF_ZONE_ID is required}"
: "${CF_PROXY_ENABLED:-false}"

if [ "$CF_PROXY_ENABLED" != "true" ] && [ "$CF_PROXY_ENABLED" != "false" ]; then
	echo >&2 "CF_PROXY_ENABLED: '$CF_PROXY_ENABLED' invalid"
	exit 1
fi 

# Slack env
: "${SLACK_BOT_ALERTING_CHANNEL:?SLACK_BOT_ALERTING_CHANNEL is required}"

# HTTPRoute envs:
#   GATEWAY_NAME - only routes whose spec.parentRefs attach to a Gateway with
#     this name are managed; this keeps internal-gateway routes from leaking
#     public CNAMEs.
#   CNAME_TARGET - the CNAME target (the apex domain); hostnames equal to it
#     are skipped.
: "${GATEWAY_NAME:?GATEWAY_NAME is required}"
: "${CNAME_TARGET:?CNAME_TARGET is required}"

# Seconds to sleep before restarting the watch pipeline after it exits.
RECONNECT_BACKOFF_SECS="${RECONNECT_BACKOFF_SECS:-5}"

slack() {
	if ! curl -sS -X POST -H "X-SLACK-CHANNEL-ID: ${SLACK_BOT_ALERTING_CHANNEL}" -d "$@" "$SLACK_URL"; then
		echo >&2 "Failed to send message to Slack: $*"
	fi
}

# Escape single quotes (' -> '') so values can be interpolated into sqlite
# statements.
sql_escape() {
	local quote="'"
	printf '%s' "${1//$quote/$quote$quote}"
}

# Perform a request against the Cloudflare DNS API, echoing the response body.
# --fail-with-body makes curl exit nonzero on HTTP errors but still emits the
# response body, so error details are never silently dropped.
cf_request() {
	local method="$1" path="$2" data="${3-}"
	local -a args=(
		--fail-with-body -sS
		-X "$method"
		-H "Authorization: Bearer ${CF_API_TOKEN}"
	)

	if [ -n "$data" ]; then
		args+=(-H "Content-Type: application/json" --data "$data")
	fi

	curl "${args[@]}" "https://api.cloudflare.com/client/v4${path}"
}

# Perform a Cloudflare DNS API write, logging failures unless the API response
# reports success.
cf_write() {
	local method="$1" path="$2" data="${3-}"
	local response rc=0

	response="$(cf_request "$method" "$path" "$data")" || rc=$?
	if [ "$rc" -ne 0 ]; then
		echo >&2 "Cloudflare ${method} ${path} failed (curl exit ${rc}): ${response}"
		return 1
	fi

	if ! jq -e '.success == true' >/dev/null 2>&1 <<< "$response"; then
		echo >&2 "Cloudflare ${method} ${path} did not report success: ${response}"
		return 1
	fi
}

get_record() {
	local domain="$1"
	local escaped escaped_response record_found response rc=0
	escaped="$(sql_escape "$domain")"

	record_found="$(sqlite3 "$dbfile" "SELECT 1 FROM records WHERE domain = '${escaped}';")"
	if [ "$record_found" = "1" ]; then
		sqlite3 "$dbfile" "SELECT response FROM records WHERE domain = '${escaped}';"
		return 0
	fi

	echo >&2 "Fetching existing CNAME record for ${domain}..."
	response="$(cf_request GET "/zones/${CF_ZONE_ID}/dns_records?type=CNAME&name=${domain}")" || rc=$?
	if [ "$rc" -ne 0 ]; then
		echo >&2 "Failed to fetch CNAME record for ${domain} (curl exit ${rc}): ${response}"
		return 1
	fi

	# Only cache responses that Cloudflare confirms as successful; otherwise
	# leave the cache alone so the next loop tries again.
	if jq -e '.success == true' >/dev/null 2>&1 <<< "$response"; then
		escaped_response="$(sql_escape "$response")"
		sqlite3 "$dbfile" "INSERT INTO records VALUES ('${escaped}', '${escaped_response}');"
	fi

	echo "$response"
}

ensure_record() {
	local domain="$1"
	local escaped response record_id target cf_payload
	escaped="$(sql_escape "$domain")"

	response="$(get_record "$domain")" || return 1

	if ! record_id="$(jq -r '.result[0].id // empty' <<< "$response" 2>/dev/null)"; then
		echo >&2 "Failed to parse Cloudflare response for ${domain}: ${response}"
		return 1
	fi

	cf_payload="$(jq -nc --arg name "$domain" --arg content "$CNAME_TARGET" --argjson proxied "$CF_PROXY_ENABLED" \
		'{type: "CNAME", name: $name, content: $content, proxied: $proxied}')"

	if [ -z "$record_id" ]; then
		slack "Creating new CNAME record for ${domain} -> ${CNAME_TARGET}"
		cf_write POST "/zones/${CF_ZONE_ID}/dns_records" "$cf_payload" || return 1
		# Drop the cached lookup so the next event refetches the new record.
		sqlite3 "$dbfile" "DELETE FROM records WHERE domain = '${escaped}';"
		return 0
	fi

	target="$(jq -r '.result[0].content // empty' <<< "$response")"
	if [ "$target" = "$CNAME_TARGET" ]; then
		echo >&2 "Record for ${domain} already correct"
		return 0
	fi

	slack "Updating CNAME record for ${domain} -> ${CNAME_TARGET} (${record_id})"
	cf_write PUT "/zones/${CF_ZONE_ID}/dns_records/${record_id}" "$cf_payload" || return 1

	sqlite3 "$dbfile" "DELETE FROM records WHERE domain = '${escaped}';"
}

delete_record() {
	local domain="$1"
	local escaped response record_id
	escaped="$(sql_escape "$domain")"

	response="$(get_record "$domain")" || return 1

	# jq renders a missing record's id as the literal string "null"; treat that
	# (and an empty result) as "record not found".
	record_id="$(jq -r '.result[0].id // empty' <<< "$response" 2>/dev/null)" || record_id=""
	if [ -z "$record_id" ] || [ "$record_id" = "null" ]; then
		echo >&2 "Failed to find record for ${domain} to delete"
		return 0
	fi

	slack "Deleting CNAME record for ${domain}"
	cf_write DELETE "/zones/${CF_ZONE_ID}/dns_records/${record_id}" "" || return 1

	sqlite3 "$dbfile" "DELETE FROM records WHERE domain = '${escaped}';"
}

# Parse one line of `kubectl get httproute -w --output-watch-events -o json`
# output into a tab-separated "EVENT<TAB>NAMESPACE<TAB>NAME<TAB>HOSTNAMES"
# record, where HOSTNAMES is space-separated. Emits nothing for events that
# should be ignored: routes not attached to a Gateway named $GATEWAY_NAME, and
# hostnames equal to $CNAME_TARGET.
parse_watch_event() {
	jq -r --arg gateway "$GATEWAY_NAME" --arg skip_host "$CNAME_TARGET" '
		select((.object.spec.parentRefs // []) | map(select(.name == $gateway)) | length > 0)
		| [.type,
		   (.object.metadata.namespace // ""),
		   (.object.metadata.name // ""),
		   ((.object.spec.hostnames // []) | map(select(. != $skip_host)) | join(" "))]
		| @tsv' <<< "$1"
}

# Dispatch a single watch event line: DELETED events remove the CNAME,
# everything else ensures it points at CNAME_TARGET. A failing hostname is
# logged and skipped; it never kills the watch loop.
resource_update() {
	local line="$1"
	local parsed event namespace route hostnames hostname
	local -a hostname_list=()

	if ! parsed="$(parse_watch_event "$line")"; then
		echo >&2 "Skipping malformed watch event: ${line}"
		return 0
	fi

	IFS=$'\t' read -r event namespace route hostnames <<< "$parsed"
	if [ -z "$event" ]; then
		# Route is not attached to GATEWAY_NAME, or had no hostnames left
		# after skipping the apex.
		return 0
	fi

	read -ra hostname_list <<< "$hostnames"
	for hostname in "${hostname_list[@]}"; do
		if [ "$event" = "DELETED" ]; then
			echo >&2 "Deleting ${hostname} for ${namespace}/${route}"
			if ! delete_record "$hostname"; then
				echo >&2 "Continuing after failed delete of ${hostname}"
			fi
		else
			echo >&2 "Ensuring ${hostname} exists for ${namespace}/${route}"
			if ! ensure_record "$hostname"; then
				echo >&2 "Continuing after failed ensure of ${hostname}"
			fi
		fi
	done
}

# The whole sqlite wrapper for records might be a bit overkill for now
dbfile="$(mktemp)"
trap 'rm -f "$dbfile"' EXIT

sqlite3 "$dbfile" 'CREATE TABLE records (domain TEXT PRIMARY KEY, response TEXT);'

while true; do
	if ! kubectl get httproute -A -w --output-watch-events -o json | \
		while read -r line; do
			if ! resource_update "$line"; then
				echo >&2 "Failed to handle watch event; continuing"
			fi
		done
	then
		echo >&2 "Watch pipeline failed; restarting after ${RECONNECT_BACKOFF_SECS}s"
	fi

	echo >&2 "Watch exited, dumping records..."
	sqlite3 >&2 "$dbfile" 'SELECT * FROM records;'

	sleep "$RECONNECT_BACKOFF_SECS"
done