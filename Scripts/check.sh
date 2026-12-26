#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
if [[ ${1:-} == --paired-client ]]; then
    print -u2 'Use READTEXT_PAIRED_CHECK=1 with no arguments to run the sandboxed client.'
    exit 2
fi
mkdir -p .build/ModuleCache
swiftc -module-cache-path .build/ModuleCache -swift-version 5 -D READTEXT_CHECKS \
    Sources/*.swift Tests/*.swift -o .build/readtext-check
if (( $# == 0 )) && [[ ${READTEXT_PAIRED_CHECK:-} == 1 || ${READTEXT_PAIRED_SPEECH:-0} != 0 ]]; then
    exec python3.12 -IB Tests/managed_integration.py --swift
fi
.build/readtext-check "$@"
