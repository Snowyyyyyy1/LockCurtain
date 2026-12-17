#!/bin/bash
# 编译生成独立离线基准与实时诊断工具 Tools/vision-guard-bench/vision-guard-bench
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
OUT="$DIR/vision-guard-bench"

xcrun swiftc -O \
  -o "$OUT" \
  "$DIR/main.swift" \
  "$ROOT/Sources/AntiPeepTypes.swift" \
  "$ROOT/Sources/FaceAligner.swift" \
  "$ROOT/Sources/FaceEmbedder.swift" \
  "$ROOT/Sources/FaceTemplateLearner.swift" \
  "$ROOT/Sources/OwnerProfileStore.swift" \
  "$ROOT/Sources/VisionGuardEngine.swift"

echo "Built: $OUT"
