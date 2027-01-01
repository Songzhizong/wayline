#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/modules.sh
work="$(mktemp -d "${TMPDIR:-/tmp}/wayline-apps.XXXXXX")"
trap 'rm -r "$work"' EXIT
build_modules "$(uname -m)" "$work"
xcrun swiftc "${flags[@]}" Wayline/Features/Rules/RuleApplications.swift Wayline/Features/Rules/RuleChanges.swift \
    Wayline/DesignSystem/ViewState.swift Wayline/DesignSystem/Foundations/ApplicationIconArtwork.swift \
    Wayline/SharedUI/Routing/RoutingGlyph.swift Wayline/Features/Rules/RuleGlyph.swift Tests/RuleApplicationsTests.swift "${objects[@]}" -o "$work/RuleApplicationsTests"
"$work/RuleApplicationsTests"
