#!/usr/bin/env bash
# fm-whoami.sh - one-shot self-diagnosis: which Claude account and usage
# bucket is THIS session running on?
#
# Usage:
#   fm-whoami.sh [--json]
#   fm-whoami.sh --help
#
# Answers, in order: the sign-in email and expiry (claude auth status), the
# home's pin (config/claude-account, "ordinary" means no token pin), the
# credential fingerprint and auth method (bin/fm-account-fingerprint.sh
# --current), which saved setup-token files under ~/.config/claude-tokens
# share that fingerprint, and the quota-axi windows for the Claude account.
#
# Matching rule: a setup-token session is token-derived, so it matches the
# token file with the same fingerprint. An ordinary-login session is
# identity-derived and cannot match any token file by fingerprint; the report
# says so instead of guessing, and lists the token files with their own
# fingerprints so the operator can compare by account email in
# ~/.config/claude-tokens/INDEX.md.
#
# Never prints, logs, or writes a token or any prefix of one. Token files are
# only handed to bin/fm-account-fingerprint.sh's owner-only loaders.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
home_dir="${FM_HOME:-$(cd "$here/.." && pwd)}"
json=0
case "${1:-}" in
  --json) json=1 ;;
  -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  "") ;;
  *) echo "fm-whoami.sh: unknown argument: $1" >&2; exit 2 ;;
esac

field() { awk -F': ' -v k="$1" '$1==k {sub(/^[^:]*: /,""); print; exit}'; }

fp_out="$(bash "$here/fm-account-fingerprint.sh" --current 2>/dev/null || true)"
auth_method="$(printf '%s\n' "$fp_out" | field auth_method)"
account="$(printf '%s\n' "$fp_out" | field account)"
fingerprint="$(printf '%s\n' "$fp_out" | field fingerprint)"

email=""; expires=""
if command -v claude >/dev/null 2>&1; then
  status_json="$(claude auth status 2>/dev/null || true)"
  if command -v jq >/dev/null 2>&1 && [ -n "$status_json" ]; then
    email="$(printf '%s' "$status_json" | jq -r '.email // empty' 2>/dev/null)"
    expires="$(printf '%s' "$status_json" | jq -r '.loginExpiresAt // empty' 2>/dev/null)"
  fi
fi

pin="ordinary"
if [ -r "$home_dir/config/claude-account" ]; then
  pin="$(head -n 1 "$home_dir/config/claude-account")"
fi

# Token files whose fingerprint equals this session's.
tok_dir="${XDG_CONFIG_HOME:-$HOME/.config}/claude-tokens"
matches=""
if [ -d "$tok_dir" ] && [ "${fingerprint:-unknown}" != "unknown" ]; then
  for f in "$tok_dir"/*.token; do
    [ -f "$f" ] || continue
    tfp="$(CLAUDE_CODE_OAUTH_TOKEN="$(tr -d ' \n' < "$f")" \
      bash "$here/fm-account-fingerprint.sh" --current 2>/dev/null | field fingerprint)"
    if [ "$tfp" = "$fingerprint" ]; then matches="$matches $(basename "$f")"; fi
  done
fi
matches="${matches# }"

quota="$(quota-axi 2>/dev/null | awk '/^  claude,/ && /all_models/ {print; exit}')"

if [ "$json" = 1 ] && command -v jq >/dev/null 2>&1; then
  jq -n --arg email "$email" --arg expires "$expires" --arg pin "$pin" \
    --arg auth "$auth_method" --arg account "$account" --arg fp "$fingerprint" \
    --arg matches "$matches" --arg quota "$quota" \
    '{email:$email,login_expires:$expires,pin:$pin,auth_method:$auth,account:$account,fingerprint:$fp,matching_token_files:($matches|split(" ")|map(select(length>0))),quota_line:$quota}'
  exit 0
fi

echo "email:       ${email:-unknown}"
echo "login until: ${expires:-unknown}"
echo "pin:         $pin   (ordinary = no setup-token pin)"
echo "auth method: ${auth_method:-unknown}"
echo "fingerprint: ${fingerprint:-unknown}"
if [ -n "$matches" ]; then
  echo "token match: $matches"
elif [ "$auth_method" = "setup token" ]; then
  echo "token match: none of the saved token files has this fingerprint"
else
  echo "token match: n/a - an ordinary login has no token file; compare by email in $tok_dir/INDEX.md"
fi
echo "quota:       ${quota:-unavailable (quota-axi gave no claude all_models line)}"
