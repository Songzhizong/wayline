#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
xcrun swiftc -swift-version 6 -parse-as-library -module-cache-path .build/cache \
    Wayline/DesignSystem/WaylineCat.swift Scripts/RenderIcon.swift -o .build/render-icon
.build/render-icon
