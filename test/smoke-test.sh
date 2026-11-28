#!/bin/bash
# End-to-end test for the image: starts a throwaway Postgres plus the Postfix
# container and checks that the image's main features work:
#   - CONF_* env vars end up in main.cf (incl. values with spaces and '=')
#   - SASL relay auth is configured
#   - local + virtual alias lookups via Postgres
#   - Postfix logs are written to Postgres via rsyslog
#   - all of the above survives a service restart inside the container
#
# Every failed check prints what was expected and what actually happened.
#
# Usage: test/smoke-test.sh <image>
#   POSTGRES_IMAGE=...  Postgres image to test against (default postgres:17-alpine)
#   KEEP_LOGS=1         print the container logs even if all checks pass
set -uo pipefail

image=${1:?usage: $0 <image>}
id="pfpg-test-$$"
net="$id-net"
pg="$id-pg"
pf="$id-postfix"

failures=0

pass() { echo "  ok    $1"; }

# fail <description> <expected> <actual> [hint]
fail() {
	failures=$((failures + 1))
	echo "  FAIL  $1"
	echo "        expected: $2"
	echo "        actual:   ${3:-<empty>}"
	[[ -n ${4:-} ]] && echo "        hint:     $4"
	return 0
}

# check_eq <description> <expected> <actual> [hint]
check_eq() {
	if [[ $3 == "$2" ]]; then pass "$1"; else fail "$@"; fi
}

die() {
	echo
	echo "ABORT: $1"
	exit 1
}

# Run a command in the postfix container without ever hanging for more than
# 20s. Prints stdout+stderr so error messages end up in the "actual" output.
in_pf() {
	local out rc
	out=$(timeout 20 docker exec "$pf" "$@" 2>&1); rc=$?
	[[ $rc == 124 ]] && out="<timed out after 20s>"
	printf '%s' "$out"
	return $rc
}
psql() { timeout 20 docker exec "$pg" psql -U postgres -d postfix -tAc "$1" 2>&1; }

# Retry a command until it succeeds or $1 seconds have passed
wait_for() {
	local deadline=$((SECONDS + $1)); shift
	while ((SECONDS < deadline)); do
		"$@" >/dev/null 2>&1 && return 0
		sleep 1
	done
	return 1
}

# Most frequent error-looking lines in the container output
container_errors() {
	docker logs "$pf" 2>&1 \
		| grep -iE 'fatal|error|warning|not found|failed' \
		| grep -v 'relayhost configuration problem' \
		| sed -E 's/^[0-9T:.+-]+ [0-9a-f]+ //' \
		| sort | uniq -c | sort -rn | head -n 5 | sed -E 's/^ *([0-9]+) /        | (x\1) /'
}

cleanup() {
	if [[ $failures -gt 0 || ${KEEP_LOGS:-} == 1 ]]; then
		echo
		echo "--- last 40 lines of postfix container output ---"
		docker logs "$pf" 2>&1 | tail -n 40 || true
	fi
	docker rm -f "$pf" "$pg" >/dev/null 2>&1 || true
	docker network rm "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Testing image: $image"
docker network create "$net" >/dev/null || die "could not create docker network $net"

docker run -d --name "$pg" --network "$net" \
	-e POSTGRES_PASSWORD=postgres -e POSTGRES_DB=postfix \
	"${POSTGRES_IMAGE:-postgres:17-alpine}" >/dev/null || die "could not start Postgres container"
# pg_isready can succeed during the init phase; wait for a real query
wait_for 60 psql "SELECT 1" || die "Postgres did not become ready within 60s"

out=$(psql "
CREATE TABLE mxaliases (alias text, forw_addr text);
CREATE TABLE virtualaliases (alias text, forw_addr text);
CREATE TABLE postfix_logs (id serial, raw_log text, created_at timestamp);
INSERT INTO mxaliases VALUES ('localalias', 'local-target@example.org');
INSERT INTO virtualaliases VALUES ('virt@example.com', 'virt-target@example.org');
") || die "could not create test tables: $out"

# Values used both for the container env and for the expectations below
mydestination='$myhostname localhost.$mydomain localhost'
recipient_restrictions='permit_mynetworks, check_recipient_access inline:{blocked@example.com=REJECT}, reject_unauth_destination'

docker run -d --name "$pf" --network "$net" \
	-e CONF_MYDOMAIN=example.com \
	-e CONF_MYHOSTNAME=mail.example.com \
	-e 'CONF_RELAYHOST=[relay.invalid]:587' \
	-e "CONF_MYDESTINATION=$mydestination" \
	-e "CONF_SMTPD_RECIPIENT_RESTRICTIONS=$recipient_restrictions" \
	-e SASL_AUTH=relayuser:relaypass \
	-e POSTGRES_HOSTS="$pg" \
	-e POSTGRES_USER=postgres \
	-e POSTGRES_PASSWORD=postgres \
	-e POSTGRES_ALIAS_DB=postfix \
	-e "POSTGRES_ALIAS_QUERY=SELECT forw_addr FROM mxaliases WHERE alias='%s'" \
	-e "POSTGRES_VALIAS_QUERY=SELECT forw_addr FROM virtualaliases WHERE alias='%s'" \
	-e POSTGRES_LOG_HOST="$pg" \
	-e POSTGRES_LOG_DB=postfix \
	-e POSTGRES_LOG_USER=postgres \
	-e POSTGRES_LOG_PASSWORD=postgres \
	-e POSTGRES_LOG_TABLE=postfix_logs \
	"$image" >/dev/null || die "could not start container from image $image"

log_count() { psql "SELECT count(*) FROM postfix_logs"; }

run_checks() {
	if wait_for 60 in_pf postfix status; then
		pass "postfix is running"
	else
		fail "postfix is running" \
			"'postfix status' succeeds within 60s" \
			"$(in_pf postfix status | tail -n1)" \
			"most frequent errors in the container output:"
		container_errors
		die "postfix never started, skipping the remaining checks"
	fi

	banner=$(timeout 20 docker exec "$pf" sh -c '(sleep 1; echo QUIT) | nc -w 5 127.0.0.1 25' 2>&1 | head -n1 | tr -d '\r')
	if [[ $banner == 220* ]]; then pass "SMTP banner on port 25: $banner"
	else fail "SMTP banner on port 25" "a line starting with '220'" "$banner"; fi

	check_eq "CONF_MYDOMAIN -> mydomain" "example.com" "$(in_pf postconf -h mydomain)"
	check_eq "CONF_RELAYHOST -> relayhost" "[relay.invalid]:587" "$(in_pf postconf -h relayhost)"
	check_eq "CONF_ value with spaces -> mydestination" "$mydestination" "$(in_pf postconf -h mydestination)"
	check_eq "CONF_ value containing '=' -> smtpd_recipient_restrictions" "$recipient_restrictions" \
		"$(in_pf postconf -h smtpd_recipient_restrictions)"

	check_eq "SASL_AUTH -> smtp_sasl_auth_enable" "yes" "$(in_pf postconf -h smtp_sasl_auth_enable)"
	check_eq "SASL_AUTH -> credentials for relayhost in sasl_passwd" "relayuser:relaypass" \
		"$(in_pf postmap -q '[relay.invalid]:587' texthash:/etc/postfix/sasl_passwd)"

	maps=$(in_pf postconf -m)
	if grep -qx pgsql <<< "$maps"; then pass "pgsql map type is available"
	else fail "pgsql map type is available" "'pgsql' listed by 'postconf -m'" "$(tr '\n' ' ' <<< "$maps")" \
		"is the postfix-pgsql package installed?"; fi

	check_eq "local alias lookup via Postgres (localalias)" "local-target@example.org" \
		"$(in_pf postmap -q localalias pgsql:/etc/postfix/pg_aliases.cf)"
	check_eq "virtual alias lookup via Postgres (virt@example.com)" "virt-target@example.org" \
		"$(in_pf postmap -q virt@example.com pgsql:/etc/postfix/pg_virtual_aliases.cf)"

	# Submit a mail so Postfix writes log lines, then check they land in Postgres
	before=$(log_count)
	out=$(timeout 20 docker exec "$pf" sh -c 'printf "Subject: test\n\nhello\n" | sendmail -f sender@example.com localalias' 2>&1) \
		|| fail "submit a test mail with sendmail" "exit code 0" "$out"
	if wait_for 30 bash -c "[[ \$(docker exec $pg psql -U postgres -d postfix -tAc 'SELECT count(*) FROM postfix_logs') -gt $before ]]"; then
		pass "Postfix logs are written to Postgres ($before -> $(log_count) rows)"
	else
		fail "Postfix logs are written to Postgres" \
			"more than $before rows in postfix_logs within 30s" \
			"$(log_count) rows" \
			"most frequent errors in the container output (rsyslog reports PG errors there):"
		container_errors
	fi

	# The alias must have been expanded by Postfix itself, not just by postmap
	q="SELECT count(*) FROM postfix_logs WHERE raw_log LIKE '%to=<local-target@example.org>%'"
	if wait_for 30 bash -c "docker exec $pg psql -U postgres -d postfix -tAc \"$q\" | grep -qv '^0$'"; then
		pass "test mail to 'localalias' was rewritten to the Postgres alias target"
	else
		fail "test mail to 'localalias' was rewritten to the Postgres alias target" \
			"a log line containing 'to=<local-target@example.org>'" \
			"$(docker logs "$pf" 2>&1 | grep 'to=<' | tail -n1)"
	fi

	check_eq "'postfix check' reports no problems" "" "$(in_pf postfix check)"
}

echo "== after start"
run_checks

# runit restarts services if they die; the run scripts must cope with that
echo "== after restarting both services"
master_pid() { timeout 20 docker exec "$pf" cat /var/spool/postfix/pid/master.pid 2>/dev/null | tr -d ' '; }
old_pid=$(master_pid)
timeout 30 docker exec "$pf" sv restart postfix rsyslog >/dev/null 2>&1
sleep 3
new_pid=$(master_pid)
if [[ -n $new_pid && $new_pid != "$old_pid" ]]; then
	pass "postfix master was restarted (pid $old_pid -> $new_pid)"
else
	fail "postfix master was restarted" "a new master pid (old: $old_pid)" "pid ${new_pid:-<none>}" \
		"the run script must 'exec' the master so runit can signal it"
fi
dup=$(docker logs --since 10s "$pf" 2>&1 | grep -c 'unable to set exclusive lock')
check_eq "no second postfix master crash-looping after restart" "0 'unable to set exclusive lock' errors" \
	"$dup 'unable to set exclusive lock' errors"
run_checks

echo
if [[ $failures -gt 0 ]]; then
	echo "$failures check(s) failed"
	exit 1
fi
echo "All checks passed"
