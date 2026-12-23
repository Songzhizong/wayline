#!/bin/bash
# Resolve the same local identity as the app. Never infer trust from the name at runtime.
set -euo pipefail
[[ $EUID != 0 ]] || exit 77
identity=$(/usr/bin/security find-identity -p codesigning | /usr/bin/awk '
    /"Wayline Local Code Signing"/ && !seen[$2]++ { print $2 }
')
if [[ ! "$identity" =~ ^[A-F0-9]{40}$ ]]; then
    echo '需要唯一的 Wayline Local Code Signing 身份，参见 docs/development.md。' >&2
    exit 1
fi
printf '%s\n' "$identity"
