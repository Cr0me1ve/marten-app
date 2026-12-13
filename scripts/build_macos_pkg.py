#!/usr/bin/env python3
"""Build an administrator-installed Marten app and isolated launchd TUN helper.

Input must already be Developer ID signed. Sign the resulting PKG using a
Developer ID Installer identity, then notarize and staple that outer PKG.
"""
import argparse
import hashlib
import pathlib
import plistlib
import re
import shutil
import subprocess
import tempfile

SERVICE = "app.marten.client.vpn-helper"
HELPER_DIR = f"/Library/PrivilegedHelperTools/{SERVICE}"


def daemon_plist():
    return {
        "Label": SERVICE,
        "ProgramArguments": [f"{HELPER_DIR}/Contents/MacOS/MartenTunHelper"],
        "MachServices": {SERVICE: True},
        "AssociatedBundleIdentifiers": ["app.marten.client"],
        "UserName": "root",
        "ProcessType": "Interactive",
        "RunAtLoad": True,
        "KeepAlive": {"SuccessfulExit": False},
    }


def script_header():
    return '''#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[[ "$(/usr/bin/id -u)" == 0 && "${3:-}" == / ]] || { echo "Install Marten on the running system volume." >&2; exit 1; }
fail() { echo "Marten: $*" >&2; exit 1; }
# Check every protected ancestor before touching or executing helper payload.
protected() {
    local path="$1" mode
    [[ ! -L "$path" ]] || fail "Unexpected symbolic link: $path"
    [[ -e "$path" ]] || return 0
    [[ "$(/usr/bin/stat -f %u "$path")" == 0 ]] || fail "Unexpected owner: $path"
    mode=$(/usr/bin/stat -f %Lp "$path")
    (( (8#$mode & 8#022) == 0 )) || fail "Writable protected path: $path"
    [[ "$(/bin/ls -lde "$path" | /usr/bin/head -1)" != *+* ]] || fail "Unexpected ACL: $path"
}
protected /Library
protected /Library/PrivilegedHelperTools
protected /Library/LaunchDaemons
'''


def preinstall():
    return script_header() + f'''
[[ ! -L /Applications && -d /Applications ]] || fail "Invalid Applications folder."
[[ ! -L /Applications/Marten.app && ! -e /Applications/Marten.localized ]] || fail "Conflicting application path."
# No kill/relaunch of a GUI or unrelated VPN. Installer's check displays this first.
if /usr/bin/pgrep -x Marten >/dev/null; then
    fail "Disconnect and quit Marten before installing. / Отключите VPN и закройте Marten перед установкой."
fi
if [[ -e '{HELPER_DIR}' ]]; then
    while IFS= read -r -d '' path; do protected "$path"; done < <(/usr/bin/find '{HELPER_DIR}' -print0)
fi
protected /Library/LaunchDaemons/{SERVICE}.plist
# Retire only Marten jobs, including the previous SMAppService installer.
for service in app.marten.client.tun-helper {SERVICE}; do
    if /bin/launchctl print "system/$service" >/dev/null 2>&1; then
        /bin/launchctl bootout "system/$service"
    fi
done
'''


def postinstall(hashes, team):
    checks = "".join(
        f'''[[ "$(/usr/bin/shasum -a 256 '{path}' | /usr/bin/cut -d ' ' -f 1)" == '{digest}' ]] || fail "Helper payload mismatch."\n'''
        for path, digest in sorted(hashes.items())
    )
    return script_header() + f'''
[[ ! -e /Applications/Marten.localized && ! -L /Applications/Marten.app ]] || fail "Conflicting application path."
[[ "$(/usr/bin/stat -f %u /Applications/Marten.app)" == 0 ]] || fail "Application is not owned by root."
while IFS= read -r -d '' path; do protected "$path"; done < <(/usr/bin/find '{HELPER_DIR}' -print0)
protected /Library/LaunchDaemons/{SERVICE}.plist
''' + checks + f'''
/usr/bin/codesign --verify --strict -R '=anchor apple generic and identifier "app.marten.client.tun-helper" and certificate leaf[subject.OU] = "{team}"' '{HELPER_DIR}/Contents/MacOS/MartenTunHelper'
/usr/bin/codesign --verify --strict -R '=anchor apple generic and certificate leaf[subject.OU] = "{team}"' '{HELPER_DIR}/Contents/Frameworks/marten-tun-helper.dylib'
'{HELPER_DIR}/Contents/MacOS/MartenTunHelper' --installation-check
/bin/launchctl enable system/{SERVICE}
/bin/launchctl bootstrap system /Library/LaunchDaemons/{SERVICE}.plist
/bin/launchctl kickstart system/{SERVICE}
/bin/launchctl print system/{SERVICE} >/dev/null
# User profiles, preferences, Keychain and other VPNs are deliberately untouched.
'''


def normalize_payload_permissions(payload):
    # Installer changes the owner to root. The build directory may have been
    # created with a restrictive umask, so include access for ordinary users.
    subprocess.run(["chmod", "-RN", str(payload)], check=True)
    subprocess.run(["chmod", "-R", "a+rX,go-w", str(payload)], check=True)


def signing_team(app):
    signed = subprocess.run(
        ["/usr/bin/codesign", "-dv", "--verbose=4", str(app)],
        capture_output=True,
        text=True,
        check=True,
    )
    team = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", signed.stderr, re.MULTILINE)
    if team is None:
        raise ValueError("Marten.app has no Apple signing team")
    return team.group(1)


def build(app, output, identity=None):
    app, output = app.resolve(), output.absolute()
    if app.name != "Marten.app" or not app.is_dir():
        raise ValueError("Expected a signed Marten.app")
    team = signing_team(app)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", "-R",
                    f'=anchor apple generic and identifier "app.marten.client" and certificate leaf[subject.OU] = "{team}"', str(app)], check=True)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    output.parent.mkdir(parents=True, exist_ok=True)
    # Keep staging on the app's volume so APFS cloning avoids a full extra copy.
    with tempfile.TemporaryDirectory(prefix="pkg-", dir=output.parent) as work:
        work = pathlib.Path(work)
        payload, scripts = work / "payload", work / "scripts"
        applications = payload / "Applications"
        applications.mkdir(parents=True)
        subprocess.run(["cp", "-cR", str(app), str(applications / app.name)], check=True)
        helper = payload / HELPER_DIR.lstrip("/")
        (helper / "Contents/MacOS").mkdir(parents=True)
        (helper / "Contents/Frameworks").mkdir()
        sources = {
            "Contents/MacOS/MartenTunHelper": app / "Contents/MacOS/MartenTunHelper",
            "Contents/Frameworks/marten-tun-helper.dylib": app / "Contents/Frameworks/marten-tun-helper.dylib",
        }
        hashes = {}
        for relative, source in sources.items():
            shutil.copy2(source, helper / relative)
            hashes[f"{HELPER_DIR}/{relative}"] = hashlib.sha256(source.read_bytes()).hexdigest()
        daemons = payload / "Library/LaunchDaemons"
        daemons.mkdir()
        daemon = daemons / f"{SERVICE}.plist"
        daemon.write_bytes(plistlib.dumps(daemon_plist()))
        hashes[f"/Library/LaunchDaemons/{SERVICE}.plist"] = hashlib.sha256(daemon.read_bytes()).hexdigest()
        normalize_payload_permissions(payload)
        scripts.mkdir()
        for name, contents in [("preinstall", preinstall()), ("postinstall", postinstall(hashes, team))]:
            path = scripts / name
            path.write_text(contents)
            path.chmod(0o755)
            subprocess.run(["/bin/bash", "-n", str(path)], check=True)
        components = work / "components.plist"
        components.write_bytes(plistlib.dumps([{
            "RootRelativeBundlePath": "Applications/Marten.app", "BundleIsRelocatable": False,
            "BundleHasStrictIdentifier": True, "BundleOverwriteAction": "upgrade",
        }]))
        component = work / "Marten-component.pkg"
        subprocess.run(["pkgbuild", "--root", str(payload), "--scripts", str(scripts),
                        "--component-plist", str(components), "--identifier", "app.marten.client.pkg",
                        "--version", version, "--install-location", "/", "--ownership", "recommended", str(component)], check=True)
        distribution = work / "Distribution.xml"
        distribution.write_text(f'''<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>Marten {version}</title>
  <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
  <domains enable_localSystem="true" enable_currentUserHome="false" enable_anywhere="false"/>
  <volume-check><allowed-os-versions><os-version min="13.0"/></allowed-os-versions></volume-check>
  <choices-outline><line choice="default"/></choices-outline>
  <choice id="default" visible="false"><pkg-ref id="app.marten.client.pkg"/></choice>
  <pkg-ref id="app.marten.client.pkg"><must-close><app id="app.marten.client"/></must-close></pkg-ref>
  <pkg-ref id="app.marten.client.pkg" version="{version}" onConclusion="none">Marten-component.pkg</pkg-ref>
</installer-gui-script>
''')
        command = ["productbuild", "--distribution", str(distribution), "--package-path", str(work)]
        if identity:
            command += ["--sign", identity, "--timestamp"]
        subprocess.run(command + [str(output)], check=True)
    return output


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    parser.add_argument("--sign", help="Developer ID Installer identity (not Application)")
    args = parser.parse_args()
    build(args.app, args.output, args.sign)
