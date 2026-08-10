#!/bin/bash
# ============================================================
# Build airaMD for PRODUCTION
# Usage: ./scripts/build_prod.sh [apk|appbundle|ios|ipa]
# ============================================================

set -e

BUILD_TYPE=${1:-appbundle}

if [ ! -f .env.prod ]; then
  echo "❌ .env.prod not found. Production builds never fall back to development credentials."
  exit 1
fi

source .env.prod

if [ -z "$SUPABASE_URL" ] || [ -z "$SUPABASE_ANON_KEY" ]; then
  echo "❌ .env.prod must define SUPABASE_URL and SUPABASE_ANON_KEY."
  exit 1
fi

if [[ "$SUPABASE_URL" != https://* ]]; then
  echo "❌ SUPABASE_URL must use https://"
  exit 1
fi

FLUTTER_BIN=${FLUTTER_BIN:-flutter}
SYMBOL_DIR="build/symbols/$BUILD_TYPE"
mkdir -p "$SYMBOL_DIR"

echo "🏗️  Building airaMD ($BUILD_TYPE) for PRODUCTION..."

if [ "$BUILD_TYPE" = "apk" ] || [ "$BUILD_TYPE" = "appbundle" ]; then
  if [ ! -f android/key.properties ]; then
    echo "❌ android/key.properties not found. Refusing to produce an unsigned production artifact."
    exit 1
  fi
fi

if [ "$BUILD_TYPE" = "ipa" ]; then
  "$FLUTTER_BIN" build ipa \
    --release \
    --obfuscate \
    --split-debug-info="$SYMBOL_DIR" \
    --dart-define=SUPABASE_URL="$SUPABASE_URL" \
    --dart-define=SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
    --dart-define=ENV=prod \
    --export-options-plist=ios/ExportOptions.plist
else
  "$FLUTTER_BIN" build "$BUILD_TYPE" \
    --release \
    --obfuscate \
    --split-debug-info="$SYMBOL_DIR" \
    --dart-define=SUPABASE_URL="$SUPABASE_URL" \
    --dart-define=SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
    --dart-define=ENV=prod
fi

echo "✅ Production build complete!"
