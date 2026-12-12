#!/usr/bin/env bash
# Print the current public-branch Steam buildid of an app (default: Barotrauma Dedicated Server).
# Tries api.steamcmd.net first, falls back to SteamCMD's app_info_print (in a container).
set -euo pipefail

APPID="${1:-1026340}"

valid() { [[ "$1" =~ ^[0-9]+$ ]]; }

id="$(curl -fsS --retry 3 --retry-delay 5 --max-time 30 "https://api.steamcmd.net/v1/info/${APPID}" \
      | jq -r --arg a "${APPID}" '.data[$a].depots.branches.public.buildid // empty' 2>/dev/null || true)"
if valid "${id}"; then
    echo "${id}"
    exit 0
fi
echo "api.steamcmd.net failed, falling back to SteamCMD" >&2

out="$(docker run --rm steamcmd/steamcmd:latest \
        +login anonymous +app_info_update 1 +app_info_print "${APPID}" +quit 2>/dev/null || true)"
# Extract buildid inside: "branches" { "public" { "buildid" "NNN" ... } }
id="$(awk '
    /"branches"/            { inbr = 1 }
    inbr && /"public"/      { inpub = 1 }
    inpub && /"buildid"/    { gsub(/"/, "", $2); print $2; exit }
' <<<"${out}")"
if valid "${id}"; then
    echo "${id}"
    exit 0
fi

echo "ERROR: could not determine Steam buildid for app ${APPID}" >&2
exit 1
