#!/bin/sh
set -eu

cd "$CI_PRIMARY_REPOSITORY_PATH"

if [ ! -f Config/User.xcconfig ]; then
    cat > Config/User.xcconfig <<EOF
DEVELOPMENT_TEAM = $CI_TEAM_ID
BASE_PRODUCT_BUNDLE_IDENTIFIER = $CI_BUNDLE_ID
CAPABILITIES = free
EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64
EOF
fi
