#!/bin/zsh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Woosh

# Cleanly removes Woosh and every piece of system state it created:
# the login item, TCC permissions, preferences, saved state and (if present)
# the password-free closed-lid sudoers rule. Leaves no dead entries behind.
set -uo pipefail

BUNDLE="com.woosh.utils"
APP="/Applications/Woosh.app"

echo "▸ Quitting…"
pkill -x Woosh 2>/dev/null || true
sleep 0.5

# Detach from the system from inside the bundle: unregisters
# the login item (no BTM tombstone) and restores normal sleep.
if [[ -x "$APP/Contents/MacOS/Woosh" ]]; then
    echo "▸ Detaching login item and restoring sleep…"
    "$APP/Contents/MacOS/Woosh" --uninstall || true
fi

echo "▸ Resetting permissions (Accessibility, Screen Recording)…"
tccutil reset All "$BUNDLE" >/dev/null 2>&1 || true

echo "▸ Removing app, preferences and saved state…"
rm -rf "$APP"
defaults delete "$BUNDLE" >/dev/null 2>&1 || true
rm -f "$HOME/Library/Preferences/$BUNDLE.plist"
rm -rf "$HOME/Library/Saved Application State/$BUNDLE.savedState"

RULES="/etc/sudoers.d/woosh-clamshell /etc/sudoers.d/vorss-clamshell"
if ls $RULES >/dev/null 2>&1; then
    echo "▸ Removing closed-lid sudoers rule (asks for your admin password)…"
    osascript -e "do shell script \"rm -f $RULES\" with administrator privileges with prompt \"Woosh uninstaller\"" || true
fi

echo "✓ Woosh fully removed."
