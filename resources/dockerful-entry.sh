#!/bin/sh
# Startup script for the "dockerful" Barotrauma server image.
# Originally by <code@yanwk.fun> (https://github.com/YanWenKun/barotrauma-server-docker).

set -eu

##############################
# Build info
##############################
if [ -f "${SCRIPTPATH}/build-info" ] ; then
    . "${SCRIPTPATH}/build-info"
    echo "Barotrauma Dedicated Server version ${BARO_VERSION}, Steam app ${STEAM_APPID} buildid ${STEAM_BUILDID}"
    echo ".NET runtime: ${DOTNET_RUNTIME}"
fi ;

# set_attr FILE XPATH-OF-ELEMENT ATTRIBUTE VALUE
# Sets (or adds) an XML attribute. xmlstarlet takes the value as a literal string and
# escapes it for XML, so any character (/ & \ " < > ' ...) is safe.
set_attr() {
    if [ "$(xmlstarlet sel -t -v "count($2)" "$1")" -lt 1 ] ; then
        echo "ERROR: element $2 not found in $1" >&2
        exit 1
    fi ;
    xmlstarlet ed -L \
        -d "$2/@$3" \
        -i "$2" -t attr -n "$3" -v "$4" \
        "$1"
}

# The game stores the server name as ServerName (older versions used "name", which it still
# reads as a fallback). Write ServerName and drop the legacy attribute so they can't disagree.
set_servername() {
    set_attr "${MNT_SERVERSETT}" /serversettings ServerName "$1"
    xmlstarlet ed -L -d /serversettings/@name "${MNT_SERVERSETT}"
}

check_int() {
    case "$2" in
        ''|*[!0-9]*) echo "ERROR: $1 must be a positive integer, got '$2'" >&2 ; exit 1 ;;
    esac
}

# Check persistence volume.
# Create files if not exist.
# Edit settings according to ENV variables.
echo "Checking directory on persistence volume..."
mkdir -p "${MOUNTPATH}/configs"
mkdir -p "${MOUNTPATH}/mods"
mkdir -p "${MOUNTPATH}/submarines"
mkdir -p "${MOUNTPATH}/multiplayer-saves"

LC_PLAYERCONF=${GAMEPATH}/config_player.xml
LC_SERVERSETT=${GAMEPATH}/serversettings.xml
LC_CLIENTPERM=${GAMEPATH}/Data/clientpermissions.xml
LC_KARMASETTG=${GAMEPATH}/Data/karmasettings.xml

MNT_PLAYERCONF=${MOUNTPATH}/configs/config_player.xml
MNT_SERVERSETT=${MOUNTPATH}/configs/serversettings.xml
MNT_CLIENTPERM=${MOUNTPATH}/configs/clientpermissions.xml
MNT_KARMASETTG=${MOUNTPATH}/configs/karmasettings.xml

TMPL_CLIENTPERM=${SCRIPTPATH}/template_clientpermissions.xml
INVALID_COMMANDS=${SCRIPTPATH}/invalid-commands.txt

##############################
# config_player.xml
##############################
if [ ! -f "${MNT_PLAYERCONF}" ] ; then
    echo "Creating new <config_player.xml>."
    cp "${LC_PLAYERCONF}" "${MNT_PLAYERCONF}"
    if [ -n "${DEFAULT_LANGUAGE}" ] ; then
        echo "DEFAULT_LANGUAGE is set, changing language setting."
        set_attr "${MNT_PLAYERCONF}" /config language "${DEFAULT_LANGUAGE}"
    fi ;
fi ;

if [ -n "${FORCE_LANGUAGE}" ] ; then
    echo "FORCE_LANGUAGE is set, changing language setting."
    set_attr "${MNT_PLAYERCONF}" /config language "${FORCE_LANGUAGE}"
fi ;

##############################
# serversettings.xml
##############################
if [ ! -f "${MNT_SERVERSETT}" ] ; then
    echo "Creating new <serversettings.xml>."
    cp "${LC_SERVERSETT}" "${MNT_SERVERSETT}"

    if [ -n "${DEFAULT_SERVERNAME}" ] ; then
        echo "DEFAULT_SERVERNAME is set, changing in-game display server name."
        set_servername "${DEFAULT_SERVERNAME}"
    fi ;
    if [ -n "${DEFAULT_PASSWORD}" ] ; then
        echo "DEFAULT_PASSWORD is set, changing server password."
        set_attr "${MNT_SERVERSETT}" /serversettings password "${DEFAULT_PASSWORD}"
    fi ;
    if [ -n "${DEFAULT_PUBLICITY}" ] ; then
        echo "DEFAULT_PUBLICITY is set, server publicity will be ${DEFAULT_PUBLICITY}."
        set_attr "${MNT_SERVERSETT}" /serversettings IsPublic "${DEFAULT_PUBLICITY}"
    fi ;
    if [ -n "${DEFAULT_MAXPLAYERS}" ] ; then
        check_int DEFAULT_MAXPLAYERS "${DEFAULT_MAXPLAYERS}"
        echo "DEFAULT_MAXPLAYERS is set, max players will be ${DEFAULT_MAXPLAYERS}."
        set_attr "${MNT_SERVERSETT}" /serversettings MaxPlayers "${DEFAULT_MAXPLAYERS}"
    fi ;
fi ;

if [ -n "${FORCE_SERVERNAME}" ] ; then
    echo "FORCE_SERVERNAME is set, changing in-game display server name."
    set_servername "${FORCE_SERVERNAME}"
fi ;
if [ -n "${FORCE_PASSWORD}" ] ; then
    echo "FORCE_PASSWORD is set, changing server password."
    set_attr "${MNT_SERVERSETT}" /serversettings password "${FORCE_PASSWORD}"
fi ;
if [ -n "${FORCE_PUBLICITY}" ] ; then
    echo "FORCE_PUBLICITY is set, server publicity will be ${FORCE_PUBLICITY}."
    set_attr "${MNT_SERVERSETT}" /serversettings IsPublic "${FORCE_PUBLICITY}"
fi ;
if [ -n "${FORCE_MAXPLAYERS}" ] ; then
    check_int FORCE_MAXPLAYERS "${FORCE_MAXPLAYERS}"
    echo "FORCE_MAXPLAYERS is set, max players will be ${FORCE_MAXPLAYERS}."
    set_attr "${MNT_SERVERSETT}" /serversettings MaxPlayers "${FORCE_MAXPLAYERS}"
fi ;

##############################
# clientpermissions.xml
##############################
write_owner_clientperm() {
    cp "${TMPL_CLIENTPERM}" "${MNT_CLIENTPERM}"
    set_attr "${MNT_CLIENTPERM}" /ClientPermissions/Client name "$1"
    set_attr "${MNT_CLIENTPERM}" /ClientPermissions/Client accountid "$2"
}

if [ ! -f "${MNT_CLIENTPERM}" ] ; then
    echo "Creating new <clientpermissions.xml>."
    if [ -n "${DEFAULT_OWNER_STEAMNAME}" ] && [ -n "${DEFAULT_OWNER_STEAMID}" ] ; then
        echo "DEFAULT_OWNER_STEAMNAME and DEFAULT_OWNER_STEAMID are both set, changing in-game server admin."
        write_owner_clientperm "${DEFAULT_OWNER_STEAMNAME}" "${DEFAULT_OWNER_STEAMID}"
    else
        cp "${LC_CLIENTPERM}" "${MNT_CLIENTPERM}"
    fi ;
fi ;

if [ -n "${FORCE_OWNER_STEAMNAME}" ] && [ -n "${FORCE_OWNER_STEAMID}" ] ; then
    echo "FORCE_OWNER_STEAMNAME and FORCE_OWNER_STEAMID are both set, changing in-game server admin."
    write_owner_clientperm "${FORCE_OWNER_STEAMNAME}" "${FORCE_OWNER_STEAMID}"
fi

# Drop console commands this server version no longer knows (e.g. from a file created by
# an older image), so the server doesn't log "not a valid console command".
# Only names known to be invalid are removed; everything else in the file is left alone.
if [ -s "${INVALID_COMMANDS}" ] && xmlstarlet val -q "${MNT_CLIENTPERM}" ; then
    while IFS= read -r cmd ; do
        [ -n "${cmd}" ] || continue
        if [ "$(xmlstarlet sel -t -v "count(//*[translate(local-name(),'COMAND','comand')='command'][@name='${cmd}'])" "${MNT_CLIENTPERM}")" -gt 0 ] ; then
            echo "Removing invalid console command '${cmd}' from <clientpermissions.xml>."
            xmlstarlet ed -L -d "//*[translate(local-name(),'COMAND','comand')='command'][@name='${cmd}']" "${MNT_CLIENTPERM}"
        fi ;
    done < "${INVALID_COMMANDS}"
fi ;

##############################
# karmasettings.xml
##############################
if [ ! -f "${MNT_KARMASETTG}" ] ; then
    echo "Creating new <karmasettings.xml>."
    cp "${LC_KARMASETTG}" "${MNT_KARMASETTG}"
fi ;

##############################

echo "Linking files to persistence volume..."

rm "${LC_PLAYERCONF}"
rm "${LC_SERVERSETT}"
rm "${LC_CLIENTPERM}"
rm "${LC_KARMASETTG}"

ln -s "${MNT_PLAYERCONF}" "${LC_PLAYERCONF}"
ln -s "${MNT_SERVERSETT}" "${LC_SERVERSETT}"
ln -s "${MNT_CLIENTPERM}" "${LC_CLIENTPERM}"
ln -s "${MNT_KARMASETTG}" "${LC_KARMASETTG}"

# Try copy (but not overwrite) local directory to persistence volume.
# Then delete and make symlink.
mkdir -p "${GAMEPATH}/Submarines/Added/."

cp -nR "${GAMEPATH}/LocalMods/."             "${MOUNTPATH}/mods/"
cp -nR "${GAMEPATH}/Submarines/Added/." "${MOUNTPATH}/submarines"
cp -nR "${SAVEPATH}/."                  "${MOUNTPATH}/multiplayer-saves"

rm -rf "${GAMEPATH}/LocalMods"
rm -rf "${GAMEPATH}/Submarines/Added"
rm -rf "${SAVEPATH}"

ln -sf "${MOUNTPATH}/mods"              "${GAMEPATH}/LocalMods"
ln -sf "${MOUNTPATH}/submarines"        "${GAMEPATH}/Submarines/Added"
ln -sf "${MOUNTPATH}/multiplayer-saves" "${SAVEPATH}"

echo "Starting Barotrauma Dedicated Server..."

exec "${GAMEPATH}/DedicatedServer"
