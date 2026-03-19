---
name: code-review
description: Review shell scripts for correctness, security, and AWS best practices. Use when the user asks to review scripts or check code quality.
---

## Shell Script Code Review

Review the specified shell script(s) for:

1. **Correctness**: `set -euo pipefail`, proper quoting, error handling
2. **Security**: No hardcoded credentials, proper use of AWS Secrets Manager
3. **Portability**: Works across AWS accounts (no hardcoded account IDs, regions)
4. **AWS Best Practices**: Proper IAM permissions, resource cleanup, cost awareness
5. **Readability**: Clear comments, consistent naming, usage documentation

Output a summary of findings with severity (HIGH/MEDIUM/LOW).
