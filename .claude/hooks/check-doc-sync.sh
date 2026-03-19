#!/bin/bash
# Hook: check if documentation needs updating after file changes
FILE_PATH="${1:-}"

if [[ -z "$FILE_PATH" ]]; then
  exit 0
fi

# Check if a script was modified
if [[ "$FILE_PATH" == *.sh ]]; then
  SCRIPT_NAME=$(basename "$FILE_PATH")
  if ! grep -q "$SCRIPT_NAME" CLAUDE.md 2>/dev/null; then
    echo "NOTE: New script '$SCRIPT_NAME' may need to be added to CLAUDE.md Project Structure"
  fi
fi

# Check if architecture doc exists when docs change
if [[ "$FILE_PATH" == docs/* ]] && [[ ! -f docs/architecture.md ]]; then
  echo "NOTE: docs/architecture.md is missing. Consider creating it."
fi
