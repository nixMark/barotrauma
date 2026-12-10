#!/usr/bin/env bash
# Smoke test for the dockerful image.
# Usage: smoke-test.sh <image>
#
# 1. First start on an empty volume with DEFAULT_* (incl. a password containing / & " \ < >).
#    Must log "Server started" within 60s, produce valid XML with the expected values,
#    and log no "not a valid console command".
# 2. Restart on the same volume with FORCE_* and different DEFAULT_*:
#    FORCE_* must win, DEFAULT_* must not touch existing files.
set -euo pipefail

IMAGE="${1:?usage: smoke-test.sh <image>}"
TIMEOUT="${SMOKE_TIMEOUT:-60}"
RUN_ID="baro-smoke-$$"
VOLUME="${RUN_ID}-vol"
FAILED=0

cleanup() {
    docker rm -f "${RUN_ID}" >/dev/null 2>&1 || true
    docker volume rm -f "${VOLUME}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; FAILED=1; }
# Capture logs first: "docker logs | grep -q" can fail under pipefail (SIGPIPE).
logs() { docker logs "${RUN_ID}" 2>&1; }
pass() { echo "ok:   $*"; }

# Read a value from a file on the volume with xmlstarlet inside the image.
xml() { # xml <file under /persistence/configs> <xmlstarlet args...>
    local f="$1"; shift
    docker run --rm -v "${VOLUME}:/persistence" --entrypoint xmlstarlet "${IMAGE}" "$@" "/persistence/configs/${f}"
}

expect_attr() { # expect_attr <file> <xpath> <expected>
    local got
    got="$(xml "$1" sel -T -t -v "$2")" || { fail "$1: cannot read $2"; return; }
    if [[ "${got}" == "$3" ]]; then pass "$1 $2 = '${got}'"; else fail "$1 $2: expected '$3', got '${got}'"; fi
}

start_and_wait() { # start_and_wait <docker run env args...>
    docker rm -f "${RUN_ID}" >/dev/null 2>&1 || true
    docker run -d --name "${RUN_ID}" -v "${VOLUME}:/persistence" "$@" "${IMAGE}" >/dev/null
    local i
    for ((i = 0; i < TIMEOUT; i++)); do
        if grep -q "Server started" <<<"$(logs)"; then
            pass "'Server started' after ${i}s"
            return 0
        fi
        if [[ "$(docker inspect -f '{{.State.Running}}' "${RUN_ID}")" != "true" ]]; then
            docker logs "${RUN_ID}" 2>&1 | tail -50
            fail "container exited before 'Server started'"
            return 1
        fi
        sleep 1
    done
    docker logs "${RUN_ID}" 2>&1 | tail -50
    fail "no 'Server started' within ${TIMEOUT}s"
    return 1
}

check_logs() {
    local logs
    logs="$(logs)"
    if grep -qi "not a valid console command" <<<"${logs}"; then
        grep -i "not a valid console command" <<<"${logs}" >&2
        fail "logs contain 'not a valid console command'"
    else
        pass "no invalid console command errors"
    fi
    if grep -q "Steam app 1026340 buildid [0-9]" <<<"${logs}"; then
        pass "build info printed: $(grep -m1 'buildid' <<<"${logs}")"
    else
        fail "build info (version/buildid) not printed at start"
    fi
}

check_valid_xml() {
    local f
    for f in serversettings.xml config_player.xml clientpermissions.xml karmasettings.xml; do
        if xml "$f" val -q >/dev/null 2>&1; then pass "$f is valid XML"; else fail "$f is not valid XML"; fi
    done
}

docker volume create "${VOLUME}" >/dev/null

NAME1='CI / Server & "Quotes" <tag> \ end'
PASS1='p/a&s"s\w<o>rd'
OWNER='CI "Owner" & co'

echo "=== Run 1: first start with DEFAULT_*"
start_and_wait \
    -e DEFAULT_SERVERNAME="${NAME1}" \
    -e DEFAULT_PASSWORD="${PASS1}" \
    -e DEFAULT_PUBLICITY=False \
    -e DEFAULT_LANGUAGE=English \
    -e DEFAULT_MAXPLAYERS=12 \
    -e DEFAULT_OWNER_STEAMNAME="${OWNER}" \
    -e DEFAULT_OWNER_STEAMID=STEAM_1:0:12345 || true
check_logs
docker stop -t 20 "${RUN_ID}" >/dev/null
check_valid_xml
expect_attr serversettings.xml /serversettings/@ServerName "${NAME1}"
expect_attr serversettings.xml /serversettings/@password "${PASS1}"
expect_attr serversettings.xml /serversettings/@IsPublic False
expect_attr serversettings.xml /serversettings/@MaxPlayers 12
expect_attr config_player.xml /config/@language English
expect_attr clientpermissions.xml /ClientPermissions/Client/@name "${OWNER}"
expect_attr clientpermissions.xml /ClientPermissions/Client/@accountid STEAM_1:0:12345
expect_attr clientpermissions.xml "count(/ClientPermissions/Client/command[@name='ban'])" 1

echo "=== Run 2: restart with FORCE_* (DEFAULT_* must be ignored now)"
# Simulate a volume from an older image: a command the current server rejects.
docker run --rm -v "${VOLUME}:/persistence" --entrypoint xmlstarlet "${IMAGE}" ed -L \
    -s /ClientPermissions/Client -t elem -n command \
    -i '/ClientPermissions/Client/command[not(@name)]' -t attr -n name -v starttraitormissionimmediately \
    /persistence/configs/clientpermissions.xml
NAME2="Forced & 'renamed'"
start_and_wait \
    -e DEFAULT_SERVERNAME=should-not-apply \
    -e DEFAULT_MAXPLAYERS=3 \
    -e FORCE_SERVERNAME="${NAME2}" \
    -e FORCE_MAXPLAYERS=16 \
    -e FORCE_PUBLICITY=False || true
check_logs
if grep -q "Removing invalid console command 'starttraitormissionimmediately'" <<<"$(logs)"; then
    pass "stale command removed from existing clientpermissions.xml"
else
    fail "stale command cleanup did not run"
fi
docker stop -t 20 "${RUN_ID}" >/dev/null
check_valid_xml
expect_attr serversettings.xml /serversettings/@ServerName "${NAME2}"
expect_attr serversettings.xml "count(/serversettings/@name)" 0
expect_attr serversettings.xml /serversettings/@password "${PASS1}"
expect_attr serversettings.xml /serversettings/@MaxPlayers 16
expect_attr clientpermissions.xml "count(//command[@name='starttraitormissionimmediately'])" 0
expect_attr clientpermissions.xml /ClientPermissions/Client/@name "${OWNER}"

echo "=== Run 3: invalid MAXPLAYERS must fail loudly"
docker rm -f "${RUN_ID}" >/dev/null 2>&1 || true
docker run -d --name "${RUN_ID}" -v "${VOLUME}:/persistence" -e FORCE_MAXPLAYERS=abc "${IMAGE}" >/dev/null
code="$(timeout 30 docker wait "${RUN_ID}" || echo still-running)"
if [[ "${code}" =~ ^[1-9][0-9]*$ ]] && grep -q "FORCE_MAXPLAYERS must be" <<<"$(logs)"; then
    pass "FORCE_MAXPLAYERS=abc rejected (exit ${code})"
else
    fail "FORCE_MAXPLAYERS=abc not rejected (exit ${code})"
fi

if [[ "${FAILED}" != 0 ]]; then
    echo "Smoke test FAILED"
    exit 1
fi
echo "Smoke test passed"
