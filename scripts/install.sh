#!/bin/zsh
# Larynx installer: builds the menu bar app from source on this Mac and opens it. Free, no account, no download of
# anything but the source and the speech model (about 500 MB, on first launch).
#
#   curl -fsSL https://raw.githubusercontent.com/StopBanning/larynx/main/scripts/install.sh | zsh
#
# LARYNX_DIR picks where the source goes (default ~/.larynx-src). Run it again to update. LARYNX_SIGN=adhoc (no
# certificate, ad hoc signature), LARYNX_KEYCHAIN and LARYNX_NO_WARM=1 pass through to make-app.sh; LARYNX_NO_OPEN=1 builds without opening (tests/install.py, CI).
# LARYNX_REF picks what to build (default: the newest release tag); LARYNX_FETCH_ONLY=1 stops after fetching.
set -euo pipefail
say() { print -P "%F{cyan}larynx:%f $*"; }
fail() { print -P "%F{red}larynx:%f $*" >&2; exit 1; }

[[ "$(uname -m)" == arm64 ]] || fail "Larynx needs an Apple Silicon Mac (M1 or later): the speech model runs on its Neural Engine."
major=$(sw_vers -productVersion | cut -d. -f1)
(( major >= 15 )) || fail "Larynx needs macOS 15 or later (this Mac has $(sw_vers -productVersion))."
if ! xcrun --find swift >/dev/null 2>&1; then
  say "Larynx is built on your Mac, which needs Apple's free command-line developer tools. A window is opening to"
  say "install them: click Install and agree. It can take 10 to 20 minutes."
  xcode-select --install 2>/dev/null || true
  fail "When that window says the software was installed, paste the same line into Terminal again."
fi
# The speech library needs Swift 6.2 or newer (Apple's developer tools version 26). Older tools fail only after a
# long wait, with a message about "traits", so check first and say what to do.
swiftv=$(xcrun swift --version 2>/dev/null | sed -nE 's/.*Swift version ([0-9]+)\.([0-9]+).*/\1 \2/p' | head -1)
if [[ -n "$swiftv" ]]; then
  smaj=${swiftv% *}; smin=${swiftv#* }
  if (( smaj < 6 || (smaj == 6 && smin < 2) )); then
    say "This Mac's developer tools have Swift $smaj.$smin; Larynx needs Swift 6.2 or newer (the tools for Xcode 26)."
    say "Open System Settings, General, Software Update, and install \"Command Line Tools for Xcode 26\" (or update Xcode)."
    fail "Then paste the same line into Terminal again."
  fi
fi

# Use this checkout when run from inside one; otherwise fetch the source (or update it).
here="${0:a:h}/.."
if [[ -f "$here/Package.swift" ]] && grep -q larynx "$here/Package.swift" 2>/dev/null; then
  src="${here:a}"
else
  src="${LARYNX_DIR:-$HOME/.larynx-src}"
  repo=https://github.com/StopBanning/larynx
  # The newest release, not whatever was merged last: a change reaches people when it is tagged.
  # LARYNX_REF=main (or any branch or tag) builds that instead.
  ref="${LARYNX_REF:-$(git ls-remote --tags --refs --sort=-v:refname "$repo" 'v*' 2>/dev/null | head -1 | sed 's|.*refs/tags/||')}"
  [[ -n "$ref" ]] || fail "Couldn't reach GitHub to find the newest Larynx release. Check the internet connection and try again."
  if [[ -d "$src/.git" ]]; then
    say "Updating the source in $src to $ref"
  else
    say "Fetching Larynx $ref into $src"
    git init --quiet "$src"
  fi
  git -C "$src" fetch --quiet --depth 1 "$repo" "$ref" || fail "Couldn't fetch Larynx $ref from GitHub. Check the internet connection and try again."
  git -C "$src" checkout --quiet --force --detach FETCH_HEAD
fi
if [[ -n "${LARYNX_FETCH_ONLY:-}" ]]; then say "Fetched the source (LARYNX_FETCH_ONLY: not built)"; exit 0; fi

# A free certificate made on this Mac, once, so each update keeps the same signature and macOS keeps Larynx's
# permissions (an ad hoc signature looks like a new app every time). Never fatal: without it the build is ad hoc.
# macOS 27 only: on macOS 15 and 26 codesign refuses a certificate the user hasn't also trusted, which is one more
# password dialog and a change to the Mac's trust settings (CI, Nov 28).
mac_major=$(sw_vers -productVersion | cut -d. -f1)
if (( mac_major < 27 )); then
  [[ "${LARYNX_SIGN:-}" == adhoc ]] || say "On this macOS Larynx is signed ad hoc: after an update, macOS may ask for its permissions again."
  LARYNX_SIGN=adhoc
fi
if [[ "${LARYNX_SIGN:-}" != adhoc ]] && ! security find-certificate -c "Larynx Local Signing" ${LARYNX_KEYCHAIN:-} >/dev/null 2>&1; then
  say "Making a free signing certificate on this Mac, so updates keep Larynx's permissions."
  "$src/scripts/make-signing-cert.sh" >/dev/null 2>&1 || say "Couldn't make the certificate; Larynx will work, but may need its permissions again after updates."
fi
if [[ "${LARYNX_SIGN:-}" != adhoc ]] && security find-certificate -c "Larynx Local Signing" ${LARYNX_KEYCHAIN:-} >/dev/null 2>&1; then
  say "Near the end of the build macOS asks for your Mac's password, to let codesign use that certificate: click Allow."
fi

say "Building Larynx. The first time takes about 5 to 10 minutes, and Terminal stays quiet while it works."
say "Leave this window open."
log="${TMPDIR:-/tmp}/larynx-build.log"
if ! "$src/scripts/make-app.sh" >"$log" 2>&1; then
  tail -n 25 "$log" >&2
  fail "The build failed. The full log is $log. Please open an issue with it attached:
  https://github.com/StopBanning/larynx/issues/new"
fi
grep -E "speech model|Larynx.app$|^could not sign" "$log" || true
if [[ -n "${LARYNX_NO_OPEN:-}" ]]; then
  # Tests and CI: build only. Never restart or open anything (a second Larynx would fight the first for the talk key).
  say "Built $HOME/Applications/Larynx.app (LARYNX_NO_OPEN: not opened)"
  exit 0
elif pgrep -x larynx >/dev/null; then
  say "Restarting Larynx on the new build (waits until you're not dictating)"
  "$src/scripts/restart-app.sh"
  if grep -q "signed with: -" "$log"; then
    say "If Larynx stops hearing its key or typing after this update, macOS forgot its permissions: in System Settings,"
    say "Privacy & Security, remove Larynx with − from Input Monitoring and Accessibility, then follow the setup window."
  fi
else
  open "$HOME/Applications/Larynx.app"
fi
say "Done. Larynx is in your menu bar; the setup window walks you through three permissions."
say "Pick your talk key in the setup window (Right Option unless you choose another), then hold it, speak, let go."
