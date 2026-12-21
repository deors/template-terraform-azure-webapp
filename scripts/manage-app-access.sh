#!/usr/bin/env bash
# manage-app-access.sh
# Grant, revoke and list who may sign in to an environment's app. Sign-in is
# by assignment to the `User` role of the enterprise application
# app-<app_name>-<env>; Terraform never manages those assignments.
#
# Usage:
#   scripts/manage-app-access.sh <app_name> <env> add    <user>
#   scripts/manage-app-access.sh <app_name> <env> remove <user>
#   scripts/manage-app-access.sh <app_name> <env> list
#
# <user> is a user principal name, an email address or an object ID. Guests
# must have been invited to the tenant first. `add` and `remove` are
# idempotent: an existing assignment, or a missing one, is reported, not an
# error.
#
# Runs as the signed-in Azure CLI account, which must own the enterprise
# application (`auth_admins`) or hold a directory role that manages app role
# assignments.
#
# Exit codes:
#   0  done (including nothing to change)
#   1  the operation failed: application, role or user not found, or an
#      Azure / Microsoft Graph call was refused
#   2  invalid invocation, or az / jq missing. Nothing was changed.
#
# Requires: az (signed in), jq.

set -uo pipefail

GRAPH="https://graph.microsoft.com/v1.0"
VALID_ENVIRONMENTS="dev staging prod"

usage() {
  echo "Usage: $0 <app_name> <env> add|remove <user>" >&2
  echo "       $0 <app_name> <env> list" >&2
  exit 2
}

die() { echo "✗ $1" >&2; exit 1; }

# graph_error <stderr text> — explain a refused Graph call.
graph_error() {
  if grep -qE 'Authorization_RequestDenied|Insufficient privileges|Forbidden|403' <<<"$1"; then
    echo "✗ Microsoft Graph refused the call: the signed-in account must own ${SP_NAME} (auth_admins) or hold a directory role that manages app role assignments." >&2
  fi
  die "$(tr '\n' ' ' <<<"$1")"
}

[[ $# -ge 3 ]] || usage
APP_NAME="$1"; ENVIRONMENT="$2"; ACTION="$3"; USER_REF="${4:-}"
[[ " ${VALID_ENVIRONMENTS} " == *" ${ENVIRONMENT} "* ]] || { echo "env must be one of: ${VALID_ENVIRONMENTS}" >&2; usage; }
case "$ACTION" in
  add|remove) [[ -n "$USER_REF" && $# -eq 4 ]] || usage ;;
  list)       [[ $# -eq 3 ]] || usage ;;
  *)          usage ;;
esac
command -v az >/dev/null || { echo "az is required" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

ERR_FILE=$(mktemp)
trap 'rm -f "$ERR_FILE"' EXIT

ACCOUNT=$(az account show --query '{tenant:tenantId, user:user.name}' -o json 2>"$ERR_FILE") \
  || die "Azure CLI is not signed in: $(tr '\n' ' ' <"$ERR_FILE")"
echo "Tenant $(jq -r .tenant <<<"$ACCOUNT"), signed in as $(jq -r .user <<<"$ACCOUNT")"

# ── Enterprise application and its User role ────────────────────────────────
SP_NAME="app-$(tr '[:upper:]' '[:lower:]' <<<"${APP_NAME}-${ENVIRONMENT}")"
SPS=$(az ad sp list --display-name "$SP_NAME" \
        --query "[?displayName=='${SP_NAME}'].{id:id, roles:appRoles}" -o json 2>"$ERR_FILE") \
  || die "Could not look up ${SP_NAME}: $(tr '\n' ' ' <"$ERR_FILE")"
case "$(jq length <<<"$SPS")" in
  1) ;;
  0) die "No enterprise application named ${SP_NAME} in this tenant" ;;
  *) die "Several enterprise applications are named ${SP_NAME}; resolve the duplicate in the portal" ;;
esac
SP_ID=$(jq -r '.[0].id' <<<"$SPS")
ROLES=$(jq -c '.[0].roles' <<<"$SPS")
ROLE_ID=$(jq -r 'map(select(.value == "User")) | .[0].id // empty' <<<"$ROLES")
[[ -n "$ROLE_ID" ]] || die "${SP_NAME} has no role with value 'User'"

assignments() {
  az rest --method get --url "${GRAPH}/servicePrincipals/${SP_ID}/appRoleAssignedTo?\$top=999" \
    --query value -o json 2>"$ERR_FILE" || graph_error "$(cat "$ERR_FILE")"
}

# ── User ─────────────────────────────────────────────────────────────────────
resolve_user() {
  local id escaped
  id=$(az ad user show --id "$USER_REF" --query id -o tsv 2>/dev/null)
  if [[ -z "$id" ]]; then
    escaped=${USER_REF//\'/\'\'}
    id=$(az ad user list --filter "mail eq '${escaped}'" --query '[].id' -o tsv 2>"$ERR_FILE") \
      || die "Could not look up user ${USER_REF}: $(tr '\n' ' ' <"$ERR_FILE")"
    [[ $(grep -c . <<<"$id") -le 1 ]] || die "Several users have the email ${USER_REF}; pass the user principal name or object ID"
  fi
  [[ -n "$id" ]] || die "No user ${USER_REF} in this tenant (guests must be invited first)"
  echo "$id"
}

case "$ACTION" in
  list)
    CURRENT=$(assignments) || exit 1
    echo "Assignments on ${SP_NAME}:"
    if [[ "$(jq length <<<"$CURRENT")" == "0" ]]; then
      echo "  (none)"
    else
      jq -r --argjson roles "$ROLES" '
        (reduce $roles[] as $r ({}; .[$r.id] = $r.value)) as $names
        | sort_by(.principalType, .principalDisplayName)[]
        | "  \($names[.appRoleId] // .appRoleId)\t\(.principalType)\t\(.principalDisplayName)\t\(.principalId)"' <<<"$CURRENT" \
        | column -t -s $'\t'
    fi
    ;;
  add)
    USER_ID=$(resolve_user) || exit 1
    CURRENT=$(assignments) || exit 1
    if [[ -n "$(jq -r --arg u "$USER_ID" --arg r "$ROLE_ID" \
                 '.[] | select(.principalId == $u and .appRoleId == $r) | .id' <<<"$CURRENT")" ]]; then
      echo "✓ ${USER_REF} is already assigned to ${SP_NAME} (User)"
      exit 0
    fi
    BODY=$(jq -cn --arg p "$USER_ID" --arg s "$SP_ID" --arg r "$ROLE_ID" \
             '{principalId: $p, resourceId: $s, appRoleId: $r}')
    az rest --method post --url "${GRAPH}/servicePrincipals/${SP_ID}/appRoleAssignedTo" \
      --headers "Content-Type=application/json" --body "$BODY" -o none 2>"$ERR_FILE" \
      || graph_error "$(cat "$ERR_FILE")"
    echo "✓ ${USER_REF} assigned to ${SP_NAME} (User); a new sign-in picks it up"
    ;;
  remove)
    USER_ID=$(resolve_user) || exit 1
    CURRENT=$(assignments) || exit 1
    IDS=$(jq -r --arg u "$USER_ID" --arg r "$ROLE_ID" \
            '.[] | select(.principalId == $u and .appRoleId == $r) | .id' <<<"$CURRENT")
    if [[ -z "$IDS" ]]; then
      echo "✓ ${USER_REF} has no User assignment on ${SP_NAME}; nothing to remove"
      exit 0
    fi
    while IFS= read -r ASSIGNMENT_ID; do
      az rest --method delete \
        --url "${GRAPH}/servicePrincipals/${SP_ID}/appRoleAssignedTo/${ASSIGNMENT_ID}" \
        -o none 2>"$ERR_FILE" || graph_error "$(cat "$ERR_FILE")"
    done <<<"$IDS"
    echo "✓ ${USER_REF} removed from ${SP_NAME} (User); an existing session lasts until it expires"
    ;;
esac
