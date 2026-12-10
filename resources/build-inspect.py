#!/usr/bin/env python3
"""Build-time inspection of the downloaded Barotrauma dedicated server.

Runs in the download stage of Dockerfile.dockerful (Python 3.6 compatible).
Fails the build (non-zero exit) on anything unexpected.

Usage: build-inspect.py <server-dir> <app-id> <commands-list> <out-dir>

Writes into <out-dir>:
  build-info                     shell-sourceable: BARO_VERSION, STEAM_BUILDID, ...
  dotnet-runtime                 "self-contained" or "Microsoft.NETCore.App <version>"
  template_clientpermissions.xml owner template with every valid console command
  invalid-commands.txt           commands from <commands-list> the server no longer knows
"""

import json
import os
import re
import sys
from xml.sax.saxutils import quoteattr


def die(msg):
    sys.stderr.write("build-inspect: ERROR: " + msg + "\n")
    sys.exit(1)


def read_runtime(server_dir):
    path = os.path.join(server_dir, "DedicatedServer.runtimeconfig.json")
    if not os.path.isfile(path):
        die("missing " + path)
    with open(path, encoding="utf-8-sig") as f:
        opts = json.load(f).get("runtimeOptions", {})

    if opts.get("includedFrameworks"):
        # Self-contained publish: the runtime ships next to the server binary.
        names = [fw.get("name") for fw in opts["includedFrameworks"]]
        if "Microsoft.NETCore.App" not in names:
            die("self-contained build without Microsoft.NETCore.App: %r" % names)
        for lib in ("libhostfxr.so", "libhostpolicy.so", "libcoreclr.so",
                    "System.Private.CoreLib.dll"):
            if not os.path.isfile(os.path.join(server_dir, lib)):
                die("self-contained runtime declared but %s is missing" % lib)
        ver = [fw["version"] for fw in opts["includedFrameworks"]
               if fw.get("name") == "Microsoft.NETCore.App"][0]
        return "self-contained", "self-contained (%s, net %s)" % (opts.get("tfm"), ver)

    frameworks = opts.get("frameworks") or ([opts["framework"]] if opts.get("framework") else [])
    if not frameworks:
        die("runtimeconfig declares neither includedFrameworks nor framework(s)")
    for fw in frameworks:
        if fw.get("name") != "Microsoft.NETCore.App":
            die("unsupported shared framework %r (only Microsoft.NETCore.App is handled)" % fw.get("name"))
    ver = frameworks[0].get("version", "")
    if not re.match(r"^\d+\.\d+\.\d+", ver):
        die("cannot parse framework version %r" % ver)
    return "Microsoft.NETCore.App " + ver, "framework-dependent (Microsoft.NETCore.App %s)" % ver


def read_buildid(server_dir, app_id):
    path = os.path.join(server_dir, "steamapps", "appmanifest_%s.acf" % app_id)
    if not os.path.isfile(path):
        die("missing " + path)
    with open(path, encoding="utf-8", errors="replace") as f:
        m = re.search(r'"buildid"\s+"(\d+)"', f.read())
    if not m:
        die("no buildid in " + path)
    return m.group(1)


def read_version(server_dir):
    with open(os.path.join(server_dir, "changelog.txt"), encoding="utf-8-sig", errors="replace") as f:
        m = re.search(r"^v(\d+\.\d+\.\d+\.\d+)", f.read(), re.M)
    if not m:
        die("cannot find version in changelog.txt")
    version = m.group(1)
    # Cross-check against the assembly's version strings.
    with open(os.path.join(server_dir, "DedicatedServer.dll"), "rb") as f:
        dll = f.read()
    if version.encode("ascii") not in dll and version.encode("utf-16-le") not in dll:
        die("changelog says %s but DedicatedServer.dll does not contain that version" % version)
    return version


def command_names(server_dir, commands_list):
    """Return (valid, invalid) console command names.

    Every console command is registered in code with its name as a string
    literal, so a name absent from the server assemblies is no longer a
    command. Names from the game's own permission presets are always valid.
    """
    blob = b""
    for dll in ("DedicatedServer.dll", "BarotraumaCore.dll"):
        p = os.path.join(server_dir, dll)
        if os.path.isfile(p):
            with open(p, "rb") as f:
                blob += f.read()
    if not blob:
        die("no server assemblies found")

    with open(commands_list, encoding="utf-8") as f:
        wanted = [l.strip() for l in f if l.strip() and not l.startswith("#")]

    presets = []
    preset_file = os.path.join(server_dir, "Data", "permissionpresets.xml")
    if os.path.isfile(preset_file):
        with open(preset_file, encoding="utf-8-sig", errors="replace") as f:
            presets = re.findall(r'<Command\s+name="([^"]+)"', f.read(), re.I)

    valid, invalid = set(presets), []
    for name in wanted:
        if name in valid or name.encode("utf-16-le") in blob:
            valid.add(name)
        else:
            invalid.append(name)
    return sorted(valid), sorted(set(invalid))


def main():
    if len(sys.argv) != 5:
        die("usage: build-inspect.py <server-dir> <app-id> <commands-list> <out-dir>")
    server_dir, app_id, commands_list, out_dir = sys.argv[1:]
    os.makedirs(out_dir, exist_ok=True)

    runtime, runtime_desc = read_runtime(server_dir)
    buildid = read_buildid(server_dir, app_id)
    version = read_version(server_dir)
    valid, invalid = command_names(server_dir, commands_list)

    with open(os.path.join(out_dir, "dotnet-runtime"), "w") as f:
        f.write(runtime + "\n")
    with open(os.path.join(out_dir, "build-info"), "w") as f:
        f.write("BARO_VERSION=%s\nSTEAM_APPID=%s\nSTEAM_BUILDID=%s\nDOTNET_RUNTIME='%s'\n"
                % (version, app_id, buildid, runtime_desc))
    with open(os.path.join(out_dir, "invalid-commands.txt"), "w") as f:
        f.writelines(n + "\n" for n in invalid)

    lines = ['<?xml version="1.0" encoding="utf-8"?>',
             "<ClientPermissions>",
             '  <Client name="" accountid="" permissions="All">']
    lines += ["    <command name=%s />" % quoteattr(n) for n in valid]
    lines += ["  </Client>", "</ClientPermissions>", ""]
    with open(os.path.join(out_dir, "template_clientpermissions.xml"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines))

    print("Barotrauma %s, Steam buildid %s, runtime: %s" % (version, buildid, runtime_desc))
    print("Owner permissions: %d commands; dropped as invalid: %s"
          % (len(valid), ", ".join(invalid) or "none"))


if __name__ == "__main__":
    main()
