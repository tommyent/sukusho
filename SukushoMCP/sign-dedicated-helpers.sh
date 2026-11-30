#!/bin/sh
set -eu

stage="$DERIVED_FILE_DIR/AgentHelpers"
mkdir -p "$stage"
for client in claude codex; do
    name="sukusho-mcp-$client"
    src="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/sukusho-mcp"
    dst="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/$name"
    cp "$src" "$stage/$name"
    if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
        constraint="$SRCROOT/SukushoMCP/$client.coderequirement"
        team=$(/usr/libexec/PlistBuddy -c "Print :team-identifier" "$constraint")
        identifier=$(/usr/libexec/PlistBuddy -c "Print :signing-identifier" "$constraint")
        set --
        if [ "$CONFIGURATION" = Release ] && [ "$EXPANDED_CODE_SIGN_IDENTITY" != - ]; then
            set -- --timestamp
        fi
        /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime "$@" \
            --identifier "com.tommyent.Sukusho.mcp.$team.$identifier" \
            --launch-constraint-parent "$constraint" "$stage/$name"
    fi
    cp "$stage/$name" "$dst"
done
