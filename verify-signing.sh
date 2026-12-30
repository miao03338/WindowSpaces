#!/bin/bash
set -euo pipefail
# Both releases must satisfy each other's designated requirement.
check() {
    local app="$1"
    /usr/bin/codesign --verify --deep --strict "$app"
    /usr/bin/codesign --verify --strict -R='identifier "local.teacherdesk.WindowSpaces" and anchor apple generic' "$app"
    /usr/bin/codesign -dv "$app" 2>&1 | grep -E '^TeamIdentifier=[A-Z0-9]{10}$' >/dev/null
}
requirement() {
    /usr/bin/codesign -dr- "$1" 2>&1 | sed -n 's/^designated => //p'
}
check "$1"
if [[ $# == 2 ]]; then
    check "$2"
    prior=$(requirement "$1")
    next=$(requirement "$2")
    [[ -n "$prior" && -n "$next" ]]
    /usr/bin/codesign --verify --strict -R="$prior" "$2"
    /usr/bin/codesign --verify --strict -R="$next" "$1"
    echo 'PASS 两个构建的签名要求互相匹配'
fi
