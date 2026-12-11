#!/bin/bash
set -euo pipefail

TAG="v$(cat VERSION)-b${GITHUB_RUN_NUMBER}"
SUM=$(shasum -a 256 out/Telewhite.dylib | cut -d' ' -f1)

gh release create "$TAG" out/Telewhite.dylib \
  --title "Telewhite plugin $TAG" \
  --notes "Коммит ${GITHUB_SHA}. SHA-256 Telewhite.dylib: ${SUM}"
