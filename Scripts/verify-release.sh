#!/bin/zsh -f
set -euo pipefail
app="${1:?Pass an application bundle}"
/usr/bin/codesign --verify --deep --strict "$app"
signature="$(/usr/bin/codesign -dv --verbose=4 "$app" 2>&1)"
[[ "$signature" == *"flags="*"runtime)"* ]] || { print -u2 "Missing Hardened Runtime"; exit 1; }
entitlements="$(/usr/bin/codesign -d --entitlements :- "$app" 2>/dev/null)"
if [[ -n "$entitlements" ]]; then
    print -rn -- "$entitlements" | /usr/bin/plutil -lint - >/dev/null
    if print -rn -- "$entitlements" | /usr/bin/plutil -convert json -o - - | /usr/bin/grep -Eq '"com.apple.security.get-task-allow":[[:space:]]*true'; then
        print -u2 "Release allows debugger attachment"
        exit 1
    fi
fi
print "PASS strict signature, hardened runtime and release permissions"
