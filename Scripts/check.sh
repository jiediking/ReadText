#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
mkdir -p .build/ModuleCache
swiftc -module-cache-path .build/ModuleCache -swift-version 5 -D READTEXT_CHECKS \
    Sources/*.swift Tests/*.swift -o .build/readtext-check
.build/readtext-check "$@"
