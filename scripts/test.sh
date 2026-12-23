#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -module-cache-path "$PWD/.build/modulecache" -swift-version 5 Sources/Core.swift Tests/main.swift -o .build/core-tests
.build/core-tests
