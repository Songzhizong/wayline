#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/modules.sh
work="$(mktemp -d "${TMPDIR:-/tmp}/wayline-analysis.XXXXXX")"
trap 'rm -rf "$work"' EXIT
build_modules "$(uname -m)" "$work"
cp Wayline/Resources/PublicSuffixList.txt "$work/"
# Construct the same package-scoped batches as the runtime without launching a core.
xcrun swiftc "${flags[@]}" -package-name waylinekit Wayline/Features/Analysis/AnalysisQuery.swift \
    Tests/AnalysisReports.swift "${objects[@]}" -o "$work/AnalysisReports"
"$work/AnalysisReports" "$@"
