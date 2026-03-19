---
name: refactor
description: Refactor shell scripts for clarity and reusability. Use when the user asks to clean up or improve scripts.
---

## Script Refactoring

Refactor the specified script(s):

1. Extract common functions into shared library (`tools/scripts/common.sh`)
2. Standardize error handling and logging patterns
3. Ensure all AWS resources are properly tagged and cleaned up
4. Make scripts idempotent (safe to re-run)
5. Update README.md if project structure changes
