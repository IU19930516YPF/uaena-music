#!/bin/bash
# Read the literal shared settings without evaluating configuration as shell code.
UAENA_IDENTITY_CONFIG="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/Config/AppIdentity.xcconfig"
uaena_setting() {
  awk -v key="$1" '$1 == key && $2 == "=" { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); print; exit }' "$UAENA_IDENTITY_CONFIG"
}
APP_NAME="$(uaena_setting UAENA_APP_NAME)"
BUNDLE_ID="$(uaena_setting UAENA_BUNDLE_IDENTIFIER)"
DEV_BUNDLE_ID="$BUNDLE_ID.dev"
REPO="$(uaena_setting UAENA_REPOSITORY)"
DEVELOPER_NAME="$(uaena_setting UAENA_DEVELOPER_NAME)"
