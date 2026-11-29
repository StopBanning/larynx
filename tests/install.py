#!/usr/bin/env python3
"""Install test: what someone else gets from scripts/install.sh.

    python3 tests/install.py

Runs the installer with HOME set to a new, empty folder, ad-hoc signing (no identity from this Mac) and nothing
opened, then checks the bundle: it exists, is ad-hoc signed, has the bundle id, the icon, the licence
texts and the microphone text, its binary runs, the new home holds no Larynx data (so the first launch starts at setup, and the build's
model warm-up downloaded nothing: the model comes in the app, with a progress bar), and the uninstall script then
leaves that home clean. Then the free local certificate, in a throwaway keychain file: install and update carry the
same signing requirement, so macOS would keep the permissions. Also: a build that fails makes the installer fail and say where the log is, never "Done".
Permissions (microphone, accessibility, input monitoring) cannot be tested this way.

The new home is under ~/work/scratch (the startup disk) and is deleted afterwards. This never restarts, opens or
replaces the Larynx you use: install.sh's LARYNX_NO_OPEN skips that, and the bundle lands in the new home.
"""
import os, plistlib, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def probe(kc, folder):
    """CI only, while the certificate fails on older macOS: which way of signing works there? Prints each result."""
    def sh(*cmd):
        r = subprocess.run(list(cmd), capture_output=True, text=True)
        return f"rc={r.returncode} {(r.stdout + r.stderr).strip()[-300:]}"
    tiny = folder / "tiny"
    subprocess.run(["clang", "-x", "c", "-", "-o", str(tiny)], input="int main(){return 0;}", text=True)
    pem = folder / "cert.pem"
    pem.write_text(subprocess.run(["security", "find-certificate", "-c", "Larynx Local Signing", "-p", str(kc)], capture_output=True, text=True).stdout)
    h = subprocess.run(["security", "find-certificate", "-c", "Larynx Local Signing", "-Z", str(kc)], capture_output=True, text=True).stdout
    h = next((l.split()[-1] for l in h.splitlines() if "SHA-1" in l), "")
    print("PROBE sw_vers", sh("sw_vers", "-productVersion"))
    print("PROBE keys", sh("security", "find-key", "-t", "private", str(kc)) if False else sh("security", "dump-keychain", str(kc))[:200])
    print("PROBE name+keychain", sh("codesign", "-f", "-s", "Larynx Local Signing", "--keychain", str(kc), str(tiny)))
    print("PROBE hash", sh("codesign", "-f", "-s", h, str(tiny)))
    print("PROBE user trust", sh("security", "add-trusted-cert", "-r", "trustRoot", "-p", "codeSign", "-k", str(kc), str(pem)))
    print("PROBE after user trust", sh("codesign", "-f", "-s", "Larynx Local Signing", "--keychain", str(kc), str(tiny)))
    print("PROBE admin trust", sh("sudo", "-n", "security", "add-trusted-cert", "-d", "-r", "trustRoot", "-p", "codeSign", "-k", "/Library/Keychains/System.keychain", str(pem)))
    print("PROBE after admin trust", sh("codesign", "-f", "-s", "Larynx Local Signing", "--keychain", str(kc), str(tiny)))
    print("PROBE find-identity", sh("security", "find-identity", "-v", "-p", "codesigning", str(kc)))


def main():
    scratch = Path.home() / "work/scratch"
    scratch.mkdir(parents=True, exist_ok=True)
    home = Path(tempfile.mkdtemp(prefix="larynx-install-", dir=scratch))
    failures = []

    def check(ok, what):
        print(f"{'ok ' if ok else 'FAIL'} {what}")
        if not ok: failures.append(what)

    try:
        env = dict(os.environ, HOME=str(home), LARYNX_SIGN="adhoc", LARYNX_NO_OPEN="1")
        r = subprocess.run(["zsh", str(ROOT / "scripts/install.sh")], env=env, capture_output=True, text=True, timeout=1800)
        check(r.returncode == 0, "install.sh finished")
        check(not (home / "Library/Application Support/Larynx").exists(), "no Larynx data in the new home (first launch starts at setup)")
        check("downloads on first launch, in the app" in r.stdout, "the warm-up downloads no model on a fresh Mac")
        app = home / "Applications/Larynx.app"
        binary = app / "Contents/MacOS/larynx"
        check(binary.exists(), "Larynx.app is in the new home's Applications")
        if binary.exists():
            sig = subprocess.run(["codesign", "-dv", str(app)], capture_output=True, text=True).stderr
            check("Signature=adhoc" in sig, "signed ad hoc (no identity from this Mac)")
            check(subprocess.run(["codesign", "--verify", str(app)], capture_output=True).returncode == 0, "signature verifies")
            info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
            check(info.get("CFBundleIdentifier") == "com.automatedworkflow.larynx", "bundle id")
            check(bool(info.get("NSMicrophoneUsageDescription")), "microphone usage text")
            check((app / "Contents/Resources/Larynx_LarynxText.bundle").exists(), "text resources travel with the app")
            check(info.get("CFBundleIconFile") == "Larynx" and (app / "Contents/Resources/Larynx.icns").exists(), "app icon")
            lic = app / "Contents/Resources/Licenses"
            check(all((lic / f).exists() for f in ["LICENSE", "CREDITS.md", "FluidAudio/LICENSE", "FluidAudio/ThirdPartyLicenses"]),
                  "licence texts and credits travel with the app")
            run = subprocess.run([str(binary), "tidy", "um so this is a test"], env=dict(env, LARYNX_DATA_DIR=str(home / "data")), capture_output=True, text=True, timeout=60)
            check(run.returncode == 0 and run.stdout.strip() == "So this is a test", "the app's binary runs")
            # Uninstall, files only (never quits an app or touches settings or permissions): the new home is left clean.
            (home / "Library/Application Support/Larynx").mkdir(parents=True, exist_ok=True)
            (home / "Documents").mkdir(exist_ok=True)
            (home / "Documents/keep.txt").write_text("not Larynx's")
            un = subprocess.run(["zsh", str(ROOT / "scripts/uninstall.sh"), "--files-only", "--yes"], env=env, capture_output=True, text=True, timeout=60)
            check(un.returncode == 0 and not app.exists() and not (home / "Library/Application Support/Larynx").exists()
                  and (home / "Documents/keep.txt").exists(), "uninstall removes the app and its data, and nothing else")
        # The free local certificate (scripts/make-signing-cert.sh), in a throwaway keychain file that never joins
        # this Mac's keychain list: install, then update, and both builds must carry the same signing requirement
        # (a certificate, not the build's own hash), which is what lets macOS keep Larynx's permissions.
        home2 = home / "cert-home"
        home2.mkdir()
        kc = home2 / "test.keychain-db"
        listed = subprocess.run(["security", "list-keychains", "-d", "user"], capture_output=True, text=True).stdout
        subprocess.run(["security", "create-keychain", "-p", "larynx-test", str(kc)], check=True)
        subprocess.run(["security", "unlock-keychain", "-p", "larynx-test", str(kc)], check=True)
        subprocess.run(["security", "set-keychain-settings", str(kc)], check=True)  # no auto-lock mid-build
        env2 = dict(os.environ, HOME=str(home2), LARYNX_NO_OPEN="1", LARYNX_KEYCHAIN=str(kc), LARYNX_KEYCHAIN_PASSWORD="larynx-test")
        env2.pop("LARYNX_SIGN", None)
        reqs, outs = [], []
        # On CI's Macs codesign found no identity in a keychain that wasn't on the user's list (Nov 28); a real login
        # keychain always is. So on CI's throwaway Mac the test keychain goes on the list for the two builds, and comes
        # off after. Never on a developer's Mac.
        on_ci = bool(os.environ.get("CI"))
        if on_ci:
            current = [k.strip().strip('"') for k in listed.split()]
            subprocess.run(["security", "list-keychains", "-d", "user", "-s", str(kc), *current], check=True)
        try:
            for _ in range(2):
                r2 = subprocess.run(["zsh", str(ROOT / "scripts/install.sh")], env=env2, capture_output=True, text=True, timeout=1800)
                outs.append(r2.stdout + r2.stderr)
                app2 = home2 / "Applications/Larynx.app"
                req = subprocess.run(["codesign", "-d", "-r-", str(app2)], capture_output=True, text=True)
                reqs.append(r2.returncode == 0 and (req.stdout + req.stderr) or "")
        finally:
            if on_ci:
                subprocess.run(["security", "list-keychains", "-d", "user", "-s", *current], check=True)
        designated = [next((l for l in x.splitlines() if l.startswith("designated")), "") for x in reqs]
        check("Making a free signing certificate" in outs[0] and "Making a free signing certificate" not in outs[1],
              "the installer makes the certificate once, before the first build")
        check(all("asks for your Mac's password" in o for o in outs), "the installer says macOS will ask for the password")
        check(all("certificate leaf" in d for d in designated) and designated[0] == designated[1],
              "install and update carry the same certificate signature, so macOS keeps the permissions")
        check(subprocess.run(["security", "list-keychains", "-d", "user"], capture_output=True, text=True).stdout == listed,
              "this Mac's keychain list is as it was")
        if not (all("certificate leaf" in d for d in designated) and designated[0] == designated[1]):
            if on_ci:
                probe(kc, home2)
            ids = subprocess.run(["security", "find-identity", "-p", "codesigning", str(kc)], capture_output=True, text=True)
            print("\n--- certificate install output\n" + outs[-1][-2000:] + "\n" + "\n".join(designated) + "\n" + ids.stdout + ids.stderr)
        # A failed build: a fake source whose make-app.sh fails. The installer must fail too, and show the log.
        fake = home / "fake-src"
        (fake / "scripts").mkdir(parents=True)
        shutil.copy(ROOT / "scripts/install.sh", fake / "scripts/install.sh")
        (fake / "Package.swift").write_text("// larynx\n")
        (fake / "scripts/make-app.sh").write_text("#!/bin/zsh\necho 'error: something broke'\nexit 1\n")
        (fake / "scripts/make-app.sh").chmod(0o755)
        bad = subprocess.run(["zsh", str(fake / "scripts/install.sh")], env=env, capture_output=True, text=True, timeout=60)
        check(bad.returncode != 0 and "Done." not in bad.stdout and "something broke" in bad.stderr and "larynx-build.log" in bad.stderr,
              "a failed build fails the installer and shows the error, never \"Done\"")
        if failures:
            print("\n--- install.sh output\n" + (r.stdout + r.stderr)[-2000:])
    finally:
        shutil.rmtree(home, ignore_errors=True)
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
