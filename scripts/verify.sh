#!/usr/bin/env bash
# verify.sh
# Canonical post-apply verification for this infrastructure template.
#
# Asserts that the deployed Web App stack matches the per-environment
# expectations encoded by this template's terraform/environments/<env>.
# The platform-eng orchestrator checks out the provisioned infrastructure repo
# and invokes this script at its canonical path (scripts/verify.sh) after
# `tofu apply`. Keeping the verification logic here — next to the
# Terraform that defines those expectations — means every infra template owns
# and governs its own assertions, so the orchestrator stays template-agnostic.
#
# Required env:
#   APP_NAME     application name
#   ENVIRONMENT  one of: dev, staging, prod
#
# Optional env:
#   MAIN_DOMAIN            root domain the environment was applied with. When
#                          set, adds the custom hostname checks: binding,
#                          certificate, DNS and, in dev, the probes on it.
#   GITHUB_STEP_SUMMARY    appended with a markdown summary when set
#   VERIFY_SUMMARY_FILE    machine-readable summary path (default /tmp/verify-summary.txt)
#
# The default *.azurewebsites.net hostname is covered by Azure's wildcard
# certificate and is checked in every environment. The custom hostname's
# certificate is the template's own, so its binding and remaining validity are
# asserted. Dev is probed over its public endpoint; staging and prod are
# Private Endpoint only and are verified through the control plane and DNS.
# Public DNS is read through a public resolver with dig; the custom hostname
# certificate is read from the environment's Key Vault and parsed with openssl.
#
# Authentication is asserted through the control plane everywhere and, in dev,
# end to end: an unauthenticated request must be redirected to sign-in, the
# health check path must stay open, and a token obtained as the end-to-end
# test client (credentials read from the environment's Key Vault) must reach
# the app. Reading those secrets needs Get/List on the vault, which the
# provisioning identity has; a local run under another identity fails that
# check honestly rather than skipping it.
#
# Exit codes:
#   0  every check passed
#   1  checks ran, at least one failed
#   2  invalid invocation — a required variable is missing or ENVIRONMENT is not
#      one of dev/staging/prod. No checks ran.
#
# All three exits write the summary file and, when GITHUB_STEP_SUMMARY is set,
# the markdown summary — including exit 2. A caller can therefore always parse
# the summary file and never has to distinguish "failed" from "never started".

set -uo pipefail   # no -e: collect all failures, then exit at the end

VALID_ENVIRONMENTS="dev staging prod"

PASSES=()
FAILURES=()

pass()  { PASSES+=("$1"); echo "  ✓ $1"; }
fail()  { FAILURES+=("$1"); echo "  ✗ $1"; }

assert_eq() {
  # $1 = label, $2 = actual, $3 = expected
  if [[ "$2" == "$3" ]]; then pass "$1 = $2"
  else fail "$1: expected '$3', got '$2'"; fi
}

assert_ge() {
  # $1 = label, $2 = actual, $3 = expected minimum
  if [[ "$2" -ge "$3" ]] 2>/dev/null; then pass "$1 = $2 (≥ $3)"
  else fail "$1: expected ≥ $3, got '$2'"; fi
}

assert_not_empty() {
  # $1 = label, $2 = actual value
  # Guards against the script's own // "missing" jq fallbacks as well as
  # the literal strings az returns for absent optional fields.
  if [[ -n "$2" && "$2" != "null" && "$2" != "None" && "$2" != "missing" ]]; then
    pass "$1 = $2"
  else
    fail "$1: expected non-empty value, got '$2'"
  fi
}

# ── Summary emission ──────────────────────────────────────────────────────────
# Every exit path routes through here, so a caller can parse the same two
# artefacts (the step summary and the summary file) regardless of whether the
# run passed, failed its checks, or was invoked incorrectly. Array expansions
# are guarded by a length test because bash 3.2 — still the default on macOS —
# treats "${empty[@]}" as an unbound variable under `set -u`.
emit_summary() {
  local app="${APP_NAME:-(unset)}"
  local env="${ENVIRONMENT:-(unset)}"

  {
    echo "## Verify · \`$app\` / \`$env\`"
    echo ""
    echo "**Passed:** ${#PASSES[@]} · **Failed:** ${#FAILURES[@]}"
    echo ""
    if [[ ${#FAILURES[@]} -gt 0 ]]; then
      echo "### Failures"
      printf -- '- %s\n' "${FAILURES[@]}"
      echo ""
    fi
    echo "<details><summary>All checks</summary>"
    echo ""
    [[ ${#PASSES[@]}   -gt 0 ]] && printf -- '- ✓ %s\n' "${PASSES[@]}"
    [[ ${#FAILURES[@]} -gt 0 ]] && printf -- '- ✗ %s\n' "${FAILURES[@]}"
    echo ""
    echo "</details>"
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

  {
    echo "environment=${env}"
    echo "passed=${#PASSES[@]}"
    echo "failed=${#FAILURES[@]}"
  } > "${VERIFY_SUMMARY_FILE:-/tmp/verify-summary.txt}"
}

# ── Input validation ──────────────────────────────────────────────────────────
# Both inputs are validated here, before the first Azure CLI call. Every problem
# is collected and reported together rather than aborting on the first one, and
# the failure path is the same one check failures take — summary always written,
# so the caller never has to special-case "the script died before producing output".
require_env() {
  # $1 = variable name, $2 = what it is, for the error message
  if [[ -z "${!1:-}" ]]; then
    FAILURES+=("$1 is required — $2")
    echo "  ✗ $1 is required — $2" >&2
  fi
}

require_env APP_NAME    "application name"
require_env ENVIRONMENT "one of: ${VALID_ENVIRONMENTS// /, }"

if [[ -n "${ENVIRONMENT:-}" && " ${VALID_ENVIRONMENTS} " != *" ${ENVIRONMENT} "* ]]; then
  FAILURES+=("ENVIRONMENT must be one of: ${VALID_ENVIRONMENTS// /, } — got '${ENVIRONMENT}'")
  echo "  ✗ ENVIRONMENT must be one of: ${VALID_ENVIRONMENTS// /, } — got '${ENVIRONMENT}'" >&2
fi

if [[ ${#FAILURES[@]} -gt 0 ]]; then
  emit_summary
  echo >&2
  echo "INVALID INVOCATION: ${#FAILURES[@]} problem(s); no checks were run." >&2
  exit 2
fi

MAIN_DOMAIN="${MAIN_DOMAIN:-}"

BASENAME="${APP_NAME}-${ENVIRONMENT}"
RG="rg-${BASENAME}"
ASP="asp-${BASENAME}"
APP="app-${BASENAME}"
PE="pe-${BASENAME}"
LAW="log-${BASENAME}"
APPI="appi-${BASENAME}"
AUTOSCALE="autoscale-${BASENAME}"
VNET="vnet-${BASENAME}"
# The flow-log storage account name is derived the same way the networking
# module derives it: "stflow" + the basename with dashes stripped, lowercased and
# truncated to the 24-character limit Azure imposes on storage account names.
FLOW_SA=$(echo "stflow${BASENAME//-/}" | tr '[:upper:]' '[:lower:]' | cut -c1-24)
# The vault name follows the keyvault module: "kv-" + basename, cut to the
# 24-character limit, with no trailing hyphen.
KV=$(echo "kv-${BASENAME}" | cut -c1-24 | sed 's/-*$//')
# Custom hostname, derived as in the modules: <app>.<env>.<main_domain>.
FQDN=""
[[ -n "$MAIN_DOMAIN" ]] && FQDN="$(echo "$APP_NAME" | tr '[:upper:]' '[:lower:]').${ENVIRONMENT}.${MAIN_DOMAIN}"
PUBLIC_RESOLVER="1.1.1.1"

# ── Per-environment expectations ──────────────────────────────────────────────
case "$ENVIRONMENT" in
  dev)
    EXPECTED_SKU=P0v3; EXPECTED_ZONE=false; EXPECTED_WORKERS=1; EXPECTED_SLOT=false
    EXPECTED_RETENTION=30; EXPECTED_AUTOSCALE=false; EXPECTED_AUTOSCALE_MIN=1
    EXPECTED_KV_PURGE=false; EXPECTED_AUTH=true
    PUBLIC_ENDPOINT=true ;;
  staging)
    EXPECTED_SKU=P1v3; EXPECTED_ZONE=false; EXPECTED_WORKERS=1; EXPECTED_SLOT=true
    EXPECTED_RETENTION=60; EXPECTED_AUTOSCALE=true;  EXPECTED_AUTOSCALE_MIN=1
    EXPECTED_KV_PURGE=false; EXPECTED_AUTH=true
    PUBLIC_ENDPOINT=false ;;
  prod)
    EXPECTED_SKU=P2v3; EXPECTED_ZONE=true;  EXPECTED_WORKERS=3; EXPECTED_SLOT=true
    EXPECTED_RETENTION=90; EXPECTED_AUTOSCALE=true;  EXPECTED_AUTOSCALE_MIN=3
    EXPECTED_KV_PURGE=true;  EXPECTED_AUTH=true
    PUBLIC_ENDPOINT=false ;;
  *)
    # Unreachable — ENVIRONMENT is validated above. Kept so that adding a value
    # to VALID_ENVIRONMENTS without adding its expectations here fails loudly,
    # and through the same reporting path as every other exit.
    FAILURES+=("ENVIRONMENT '$ENVIRONMENT' is accepted but has no expectation set")
    emit_summary
    echo "INVALID INVOCATION: no expectation set for '$ENVIRONMENT'." >&2
    exit 2 ;;
esac

echo "Verifying $APP_NAME / $ENVIRONMENT (RG=$RG)"
echo "  Plan: $ASP  App: $APP  VNet: $VNET  Workspace: $LAW  Vault: $KV"

# ── Resource group ────────────────────────────────────────────────────────────
echo "::group::Resource group"
RG_STATE=$(az group show -n "$RG" --query properties.provisioningState -o tsv 2>/dev/null || echo "missing")
assert_eq "RG provisioningState" "$RG_STATE" "Succeeded"
echo "::endgroup::"

# ── App Service Plan ──────────────────────────────────────────────────────────
echo "::group::App Service Plan"
ASP_JSON=$(az appservice plan show -n "$ASP" -g "$RG" -o json 2>/dev/null || echo '{}')
assert_eq "ASP SKU"           "$(jq -r '.sku.name      // "missing"' <<<"$ASP_JSON")" "$EXPECTED_SKU"
# .properties.zoneRedundant is the authoritative location; the flat
# .zoneRedundant at the top of the response is unreliably populated by `az`
# (often null even when the plan is genuinely zone-redundant).
assert_eq "ASP zoneRedundant" "$(jq -r '.properties.zoneRedundant // .zoneRedundant // false' <<<"$ASP_JSON")" "$EXPECTED_ZONE"
# .sku.capacity is the authoritative worker count; .numberOfWorkers is unreliable
# across CLI versions and often reports 0 even when capacity is set.
assert_ge "ASP workerCount"   "$(jq -r '.sku.capacity // 0'          <<<"$ASP_JSON")" "$EXPECTED_WORKERS"
echo "::endgroup::"

# ── Web App ───────────────────────────────────────────────────────────────────
echo "::group::Web App"
WA_JSON=$(az webapp show -n "$APP" -g "$RG" -o json 2>/dev/null || echo '{}')
assert_eq "WebApp state"      "$(jq -r '.state         // "missing"' <<<"$WA_JSON")" "Running"
assert_eq "WebApp httpsOnly"  "$(jq -r '.httpsOnly     // false'     <<<"$WA_JSON")" "true"
assert_eq "WebApp identity"   "$(jq -r '.identity.type // "None"'    <<<"$WA_JSON")" "UserAssigned"

CFG_JSON=$(az webapp config show -n "$APP" -g "$RG" -o json 2>/dev/null || echo '{}')
APP_HEALTH_PATH=$(jq -r '.healthCheckPath // "missing"' <<<"$CFG_JSON")
assert_eq "minTlsVersion"     "$(jq -r '.minTlsVersion    // "missing"' <<<"$CFG_JSON")" "1.3"
assert_eq "scmMinTlsVersion"  "$(jq -r '.scmMinTlsVersion // "missing"' <<<"$CFG_JSON")" "1.3"
assert_eq "ftpsState"         "$(jq -r '.ftpsState     // "missing"' <<<"$CFG_JSON")" "Disabled"
assert_eq "http20Enabled"     "$(jq -r '.http20Enabled // false'     <<<"$CFG_JSON")" "true"
echo "::endgroup::"

# ── Private Endpoint ──────────────────────────────────────────────────────────
echo "::group::Private Endpoint"
PE_JSON=$(az network private-endpoint show -n "$PE" -g "$RG" -o json 2>/dev/null || echo '{}')
assert_eq "PE provisioningState" "$(jq -r '.provisioningState // "missing"' <<<"$PE_JSON")" "Succeeded"
echo "::endgroup::"

# ── Diagnostic settings and logging ───────────────────────────────────────────
# The site and the staging slot each need their own diagnostic setting to the
# environment's workspace, and HTTP logs on the filesystem: on a Linux
# container app that setting, not the application logging level, is what
# writes container stdout to the log stream. Resource IDs are compared
# lowercased: ARM does not preserve their casing.
echo "::group::Diagnostic settings"
WA_ID=$(jq -r '.id // ""' <<<"$WA_JSON")
DIAG=$(echo "diag-${BASENAME}" | tr '[:upper:]' '[:lower:]')
LAW_ID=$(az monitor log-analytics workspace show -n "$LAW" -g "$RG" --query id -o tsv 2>/dev/null | tr '[:upper:]' '[:lower:]')
verify_logging() {
  # $1 = label, $2 = site resource ID, $3 = diagnostic setting name, $4.. = extra `az webapp log show` args
  local label=$1 id=$2 diag=$3
  shift 3
  local diag_json
  diag_json=$(az monitor diagnostic-settings show --resource "$id" -n "$diag" -o json 2>/dev/null || echo '{}')
  assert_eq "$label diagnostic setting workspace" \
    "$(jq -r '.workspaceId // "missing"' <<<"$diag_json" | tr '[:upper:]' '[:lower:]')" "${LAW_ID:-missing}"
  assert_eq "$label console logs to Log Analytics" \
    "$(jq -r '[.logs[]? | select(.category=="AppServiceConsoleLogs" and .enabled)] | length > 0' <<<"$diag_json")" "true"
  assert_eq "$label HTTP logs on the filesystem (log stream)" \
    "$(az webapp log show -n "$APP" -g "$RG" "$@" --query httpLogs.fileSystem.enabled -o tsv 2>/dev/null || echo missing)" "true"
}
verify_logging "WebApp" "${WA_ID:-missing}" "$DIAG"
if [[ "$EXPECTED_SLOT" == true ]]; then
  verify_logging "Slot" "${WA_ID:-missing}/slots/staging" "${DIAG}-staging" --slot staging
else
  pass "Staging slot logging not checked (no slot expected for $ENVIRONMENT)"
fi
echo "::endgroup::"

# ── Log Analytics ─────────────────────────────────────────────────────────────
# Retention is asserted against the per-environment expectation (30/60/90) —
# a workspace that exists but silently fell back to the 30-day default would
# otherwise pass unnoticed in staging and prod.
echo "::group::Log Analytics"
LAW_JSON=$(az monitor log-analytics workspace show -n "$LAW" -g "$RG" -o json 2>/dev/null || echo '{}')
assert_eq "Workspace provisioningState" "$(jq -r '.provisioningState // "missing"' <<<"$LAW_JSON")" "Succeeded"
assert_eq "Workspace retentionInDays"   "$(jq -r '.retentionInDays   // 0'         <<<"$LAW_JSON")" "$EXPECTED_RETENTION"
echo "::endgroup::"

# ── Application Insights ──────────────────────────────────────────────────────
echo "::group::Application Insights"
APPI_JSON=$(az monitor app-insights component show -a "$APPI" -g "$RG" -o json 2>/dev/null || echo '{}')
assert_not_empty "App Insights instrumentation key" "$(jq -r '.instrumentationKey // "missing"' <<<"$APPI_JSON")"
assert_eq "App Insights workspace linked" "$(jq -r 'if .workspaceResourceId then "linked" else "unlinked" end' <<<"$APPI_JSON")" "linked"
echo "::endgroup::"

# ── Metric alerts ─────────────────────────────────────────────────────────────
# Existence and enablement only, not fired/resolved state: evaluating an alert
# needs metric history that a fresh apply does not have, so asserting on state
# would flake on every new deployment. `enabled` is configuration, not
# evaluation, so it is safe to assert. Metric alerts are hard-deleted on
# destroy, so a torn-down stack fails these checks correctly.
echo "::group::Metric alerts"
for ALERT in "alert-cpu-${BASENAME}" "alert-memory-${BASENAME}" "alert-health-${BASENAME}"; do
  ALERT_JSON=$(az monitor metrics alert show -n "$ALERT" -g "$RG" -o json 2>/dev/null || echo '{}')
  assert_eq "Alert $ALERT enabled" "$(jq -r '.enabled // "missing"' <<<"$ALERT_JSON")" "true"
done
echo "::endgroup::"

# ── Autoscale (staging + prod only) ───────────────────────────────────────────
echo "::group::Autoscale"
if [[ "$EXPECTED_AUTOSCALE" == true ]]; then
  AS_JSON=$(az monitor autoscale show -n "$AUTOSCALE" -g "$RG" -o json 2>/dev/null || echo '{}')
  assert_eq "Autoscale enabled"     "$(jq -r '.enabled // false'                        <<<"$AS_JSON")" "true"
  assert_ge "Autoscale min capacity" "$(jq -r '.profiles[0].capacity.minimum // 0'        <<<"$AS_JSON")" "$EXPECTED_AUTOSCALE_MIN"
  # 4 rules: CPU out/in + memory out/in — a missing scale-in rule must fail
  assert_ge "Autoscale rules"        "$(jq -r '(.profiles[0].rules // []) | length'       <<<"$AS_JSON")" 4
else
  pass "Autoscale disabled (not expected for $ENVIRONMENT)"
fi
echo "::endgroup::"

# ── Networking ────────────────────────────────────────────────────────────────
# The flow log itself lives in the Network Watcher resource group, which this
# script cannot address without knowing the region. Asserting the VNet and the
# flow-log storage account — both in the app resource group — verifies the same
# plumbing without needing a region input.
echo "::group::Networking"
VNET_JSON=$(az network vnet show -n "$VNET" -g "$RG" -o json 2>/dev/null || echo '{}')
assert_eq "VNet provisioningState" "$(jq -r '.provisioningState // "missing"' <<<"$VNET_JSON")" "Succeeded"
assert_ge "VNet subnets"           "$(jq -r '(.subnets // []) | length'       <<<"$VNET_JSON")" 2
FLOW_JSON=$(az storage account show -n "$FLOW_SA" -g "$RG" -o json 2>/dev/null || echo '{}')
assert_eq "Flow-log storage provisioningState" "$(jq -r '.provisioningState // "missing"' <<<"$FLOW_JSON")" "Succeeded"
echo "::endgroup::"

# ── Staging slot (staging + prod only) ────────────────────────────────────────
# The group is always emitted, even when no slot is expected, so a caller
# reading the output never has to infer whether a check was skipped or lost.
echo "::group::Staging slot"
if [[ "$EXPECTED_SLOT" == true ]]; then
  SLOT_STATE=$(az webapp deployment slot list -n "$APP" -g "$RG" \
    --query "[?name=='staging'].state | [0]" -o tsv 2>/dev/null || echo "missing")
  assert_eq "Staging slot state" "${SLOT_STATE:-missing}" "Running"

  # Swap-readiness: health check swaps with the general site config, so the
  # slot must mirror the app; the App Insights role name labels the slot, not
  # the container, so it must be pinned as a sticky (slot) setting.
  SLOT_HEALTH_PATH=$(az webapp config show -n "$APP" -g "$RG" --slot staging \
    --query healthCheckPath -o tsv 2>/dev/null || echo "missing")
  assert_eq "Slot healthCheckPath mirrors app" "${SLOT_HEALTH_PATH:-missing}" "$APP_HEALTH_PATH"

  ROLE_NAME_STICKY=$(az webapp config appsettings list -n "$APP" -g "$RG" -o json 2>/dev/null \
    | jq -r '[.[] | select(.name=="APPLICATIONINSIGHTS_ROLE_NAME")][0].slotSetting // "missing"')
  assert_eq "APPLICATIONINSIGHTS_ROLE_NAME is sticky" "$ROLE_NAME_STICKY" "true"

  # Non-sticky settings travel with a swap: a key present on only one side
  # moves between the app and the slot on every release.
  APP_SETTINGS_JSON=$(az webapp config appsettings list -n "$APP" -g "$RG" -o json 2>/dev/null || echo '[]')
  SLOT_SETTINGS_JSON=$(az webapp config appsettings list -n "$APP" -g "$RG" --slot staging -o json 2>/dev/null || echo '[]')
  # Prints the non-sticky keys found on one side only, or "none".
  NONSTICKY_DIFF=$(jq -rn --argjson app "$APP_SETTINGS_JSON" --argjson slot "$SLOT_SETTINGS_JSON" '
    def names: [.[] | select(.slotSetting != true) | .name];
    ($app | names) as $a | ($slot | names) as $s
    | if ($a | length) == 0 or ($s | length) == 0 then "settings unreadable"
      else ([($a - $s)[] | "app only: \(.)"] + [($s - $a)[] | "slot only: \(.)"])
           | if length == 0 then "none" else join(", ") end
      end' 2>/dev/null || echo "settings unreadable")
  assert_eq "Non-sticky app settings differing between app and slot" "$NONSTICKY_DIFF" "none"
  for SIDE in app slot; do
    if [[ "$SIDE" == app ]]; then JSON=$APP_SETTINGS_JSON; LABEL="App"; else JSON=$SLOT_SETTINGS_JSON; LABEL="Slot"; fi
    assert_eq "$LABEL DOCKER_ENABLE_CI" \
      "$(jq -r '[.[] | select(.name=="DOCKER_ENABLE_CI")][0].value // "missing"' <<<"$JSON" 2>/dev/null || echo "missing")" "false"
  done
else
  pass "Staging slot not provisioned (not expected for $ENVIRONMENT)"
fi
echo "::endgroup::"

# ── Key Vault ─────────────────────────────────────────────────────────────────
echo "::group::Key Vault"
KV_JSON=$(az keyvault show -n "$KV" -g "$RG" -o json 2>/dev/null || echo '{}')
assert_not_empty "Key Vault id"         "$(jq -r '.id // "missing"' <<<"$KV_JSON")"
assert_eq "Key Vault softDelete"        "$(jq -r '.properties.enableSoftDelete // false'      <<<"$KV_JSON")" "true"
assert_eq "Key Vault purgeProtection"   "$(jq -r '.properties.enablePurgeProtection // false' <<<"$KV_JSON")" "$EXPECTED_KV_PURGE"
assert_eq "Key Vault RBAC authorization" "$(jq -r '.properties.enableRbacAuthorization // false' <<<"$KV_JSON")" "false"
if [[ "$EXPECTED_AUTH" == true ]]; then
  # Listing needs the List permission on the vault; a caller without it sees
  # every secret reported missing, which is the honest outcome.
  KV_SECRETS=$(az keyvault secret list --vault-name "$KV" --query "[].name" -o tsv 2>/dev/null || echo "")
  for SECRET in easyauth-client-secret e2e-tenant-id e2e-client-id e2e-client-secret e2e-scope; do
    if grep -qx "$SECRET" <<<"$KV_SECRETS"; then pass "Secret $SECRET present"
    else fail "Secret $SECRET missing (or no List permission on $KV)"; fi
  done
fi
echo "::endgroup::"

# ── Authentication ────────────────────────────────────────────────────────────
# App Service authentication (V2 settings) with Microsoft Entra ID. The slot
# must mirror the app because these settings swap with the site config. Read
# through ARM: `az webapp auth show` returns the legacy V1 shape unless the
# authV2 extension happens to be installed.
echo "::group::Authentication"
auth_settings_v2() {
  # $1 = site resource ID (app or slot); prints the V2 properties or {}
  az rest --method GET \
    --url "https://management.azure.com${1}/config/authsettingsV2/list?api-version=2024-04-01" \
    --query properties -o json 2>/dev/null || echo '{}'
}
if [[ "$EXPECTED_AUTH" == true ]]; then
  AUTH_JSON=$(auth_settings_v2 "$WA_ID")
  assert_eq "Auth enabled"               "$(jq -r '.platform.enabled // false'                         <<<"$AUTH_JSON")" "true"
  assert_eq "Auth requireAuthentication" "$(jq -r '.globalValidation.requireAuthentication // false'  <<<"$AUTH_JSON")" "true"
  assert_eq "Auth unauthenticated action" "$(jq -r '.globalValidation.unauthenticatedClientAction // "missing"' <<<"$AUTH_JSON")" "RedirectToLoginPage"
  if [[ "$APP_HEALTH_PATH" == "/" ]]; then
    assert_eq "Auth does not exclude / (health path is the root)" \
      "$(jq -r '(.globalValidation.excludedPaths // []) | index("/") != null' <<<"$AUTH_JSON")" "false"
  else
    assert_eq "Auth excludes health check path" \
      "$(jq -r --arg p "$APP_HEALTH_PATH" '(.globalValidation.excludedPaths // []) | index($p) != null' <<<"$AUTH_JSON")" "true"
  fi

  AUTH_CLIENT_ID=$(jq -r '.identityProviders.azureActiveDirectory.registration.clientId // "missing"' <<<"$AUTH_JSON")
  assert_not_empty "Auth Entra clientId" "$AUTH_CLIENT_ID"

  if [[ "$EXPECTED_SLOT" == true ]]; then
    SLOT_CLIENT_ID=$(auth_settings_v2 "${WA_ID}/slots/staging" \
      | jq -r '.identityProviders.azureActiveDirectory.registration.clientId // "missing"')
    assert_eq "Slot auth clientId mirrors app" "${SLOT_CLIENT_ID:-missing}" "$AUTH_CLIENT_ID"
  fi

  # Sign-in is by assignment. People are assigned by the app's owners outside
  # Terraform, so they are listed, not asserted; the test client's assignment
  # is Terraform's and is asserted.
  AUTH_SP_JSON=$(az ad sp show --id "$AUTH_CLIENT_ID" -o json 2>/dev/null || echo '{}')
  # jq's // treats false as absent, so test for null explicitly.
  assert_eq "Enterprise app requires assignment" \
    "$(jq -r 'if .appRoleAssignmentRequired == null then "missing" else (.appRoleAssignmentRequired|tostring) end' <<<"$AUTH_SP_JSON")" "true"

  AUTH_SP_ID=$(jq -r '.id // ""' <<<"$AUTH_SP_JSON")
  ASSIGNED_JSON=$(az rest --method GET \
    --url "https://graph.microsoft.com/v1.0/servicePrincipals/${AUTH_SP_ID:-missing}/appRoleAssignedTo" \
    -o json 2>/dev/null || echo '{"value":[]}')
  E2E_CLIENT_ID=$(az keyvault secret show --vault-name "$KV" -n e2e-client-id --query value -o tsv 2>/dev/null || echo "")
  E2E_SP_ID=$(az ad sp show --id "${E2E_CLIENT_ID:-missing}" --query id -o tsv 2>/dev/null || echo "missing")
  assert_eq "Test client assigned to the app" \
    "$(jq -r --arg id "${E2E_SP_ID:-missing}" '[.value[] | select(.principalId==$id)] | length > 0' <<<"$ASSIGNED_JSON")" "true"
  ASSIGNED_USERS=$(jq -r '[.value[] | select(.principalType=="User") | .principalDisplayName] | join(", ")' <<<"$ASSIGNED_JSON")
  pass "Assigned users (managed by the app owners, not Terraform): ${ASSIGNED_USERS:-none}"
else
  pass "Authentication not expected for $ENVIRONMENT"
fi
echo "::endgroup::"

# ── Custom hostname (MAIN_DOMAIN only) ────────────────────────────────────────
# The binding must use SNI with a certificate that covers the FQDN and is not
# close to expiry: renewal happens on apply, so a certificate inside 14 days
# means no apply has run in its renewal window. Ownership is proved by the
# asuid TXT record, which App Service reads from public DNS in every
# environment. The FQDN itself is public in dev only; staging and prod resolve
# it inside the VNet, to the Private Endpoint, and publish no address.
echo "::group::Custom hostname"
public_dns() {
  # $1 = record type, $2 = name; prints the answers, one per line
  dig +short "$1" "$2" "@${PUBLIC_RESOLVER}" 2>/dev/null | sed 's/^"//; s/"$//'
}
if [[ -z "$FQDN" ]]; then
  pass "No custom hostname (MAIN_DOMAIN unset) — binding, certificate and DNS checks skipped"
else
  BINDING_JSON=$(az webapp config hostname list --webapp-name "$APP" -g "$RG" -o json 2>/dev/null \
    | jq -c --arg h "$FQDN" '[.[] | select((.name | split("/") | last) == $h)][0] // {}' 2>/dev/null || echo '{}')
  assert_eq "Hostname binding ${FQDN} sslState" "$(jq -r '.sslState // "missing"' <<<"$BINDING_JSON")" "SniEnabled"

  # The certificate is read from the vault: App Service's copy leaves its host
  # names and expiry empty until its own sync from the vault completes.
  THUMBPRINT=$(jq -r '.thumbprint // ""' <<<"$BINDING_JSON" | tr '[:lower:]' '[:upper:]')
  KV_CERT_JSON=$(az keyvault certificate show --vault-name "$KV" -n custom-hostname -o json 2>/dev/null || echo '{}')
  assert_eq "Bound certificate is the vault's current custom-hostname certificate" \
    "${THUMBPRINT:-missing}" "$(jq -r '.x509ThumbprintHex // "not in vault"' <<<"$KV_CERT_JSON" | tr '[:lower:]' '[:upper:]')"
  CERT_SANS=$(jq -r '.cer // ""' <<<"$KV_CERT_JSON" | openssl base64 -d -A 2>/dev/null \
    | openssl x509 -inform DER -noout -text 2>/dev/null \
    | grep -oE 'DNS:[^,[:space:]]+' | sed 's/^DNS://' || true)
  assert_eq "Certificate covers ${FQDN}" \
    "$(grep -qxF "$FQDN" <<<"$CERT_SANS" && echo true || echo false)" "true"
  CERT_DAYS=$(jq -r '(.attributes.expires // "") | sub("\\.[0-9]+"; "") | sub("(Z|[+]00:00)$"; "") | if . == "" then "missing" else ((. + "Z" | fromdateiso8601) - now) / 86400 | floor end' <<<"$KV_CERT_JSON" 2>/dev/null || echo "missing")
  assert_ge "Certificate days to expiry" "$CERT_DAYS" 15

  if ! command -v dig >/dev/null 2>&1; then
    fail "DNS checks for ${FQDN}: dig not found (install dnsutils / bind-tools)"
  else
    assert_eq "Public TXT asuid.${FQDN} matches the app's verification ID" \
      "$(public_dns TXT "asuid.${FQDN}" | head -1)" "$(jq -r '.customDomainVerificationId // "missing"' <<<"$WA_JSON")"
    if [[ "$PUBLIC_ENDPOINT" == "true" ]]; then
      assert_eq "Public CNAME ${FQDN}" "$(public_dns CNAME "$FQDN" | head -1)" "$(jq -r '.defaultHostName // "missing"' <<<"$WA_JSON")."
    else
      PUBLIC_ANSWERS=$(public_dns A "$FQDN"; public_dns CNAME "$FQDN")
      assert_eq "Public A/CNAME answers for ${FQDN}" "$(echo $PUBLIC_ANSWERS)" ""
    fi
  fi

  if [[ "$PUBLIC_ENDPOINT" != "true" ]]; then
    PE_NIC=$(jq -r '.networkInterfaces[0].id // ""' <<<"$PE_JSON")
    PE_IP=$(az network nic show --ids "${PE_NIC:-missing}" --query 'ipConfigurations[0].privateIPAddress' -o tsv 2>/dev/null || echo "")
    PRIVATE_A=$(az network private-dns record-set a show -g "$RG" -z "$FQDN" -n @ \
      --query 'aRecords[0].ipv4Address' -o tsv 2>/dev/null || echo "")
    assert_eq "Private A ${FQDN} (VNet-only zone) = Private Endpoint IP" "${PRIVATE_A:-missing}" "${PE_IP:-unknown}"
  fi
fi
echo "::endgroup::"

# ── Public endpoint (dev only) ────────────────────────────────────────────────
# Dev keeps its public endpoint open so runners outside the VNet can probe it:
# the default hostname and, with MAIN_DOMAIN, the custom one, which is
# served from the same app. curl verifies the certificate chain by default, so
# a TLS failure surfaces as a connection error (000) rather than a status code.
#
# Staging and prod are reachable only through the Private Endpoint, so a
# request from a runner outside the VNet would fail for a correct
# configuration — those environments rely on the assertions above instead.
echo "::group::Public endpoint"
http_code() {
  # $1 = URL, remaining args = extra curl options; prints the status code.
  # curl already prints "000" when the connection fails, so the fallback
  # replaces that value rather than being appended to it.
  local url="$1" code
  shift
  code=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" "$@" "$url" 2>/dev/null) || code="000"
  echo "${code:-000}"
}

probe_host() {
  # $1 = hostname. Unauthenticated, App Service redirects browser-looking
  # clients (HTML Accept header and a browser User-Agent) and answers 401 to
  # everything else, so a plain curl is the API case and a curl posing as a
  # browser is the browser case. The health check path is exempt for external
  # monitors — unless it is "/", which the template never opens; the platform
  # probe authenticates itself anyway.
  local host="$1"
  if [[ "$EXPECTED_AUTH" != true ]]; then
    assert_eq "HTTPS https://${host}/" "$(http_code "https://${host}/")" "200"
    return
  fi
  assert_eq "HTTPS GET https://${host}/ without credentials (API client)" "$(http_code "https://${host}/")" "401"
  assert_eq "HTTPS GET https://${host}/ without credentials (browser) redirects to sign-in" \
    "$(http_code "https://${host}/" -H "Accept: text/html,application/xhtml+xml" -A "Mozilla/5.0 (verify.sh)")" "302"
  if [[ "$APP_HEALTH_PATH" == "/" ]]; then
    pass "Health check path is / — kept behind sign-in (placeholder image); platform probe unaffected"
  else
    assert_eq "HTTPS GET https://${host}${APP_HEALTH_PATH} without credentials" "$(http_code "https://${host}${APP_HEALTH_PATH}")" "200"
  fi
  if [[ -n "$E2E_TOKEN" ]]; then
    assert_eq "HTTPS GET https://${host}/ as end-to-end client" \
      "$(http_code "https://${host}/" -H "Authorization: Bearer ${E2E_TOKEN}")" "200"
  fi
}

HOSTNAME_DEFAULT=$(jq -r '.defaultHostName // ""' <<<"$WA_JSON")
if [[ "$PUBLIC_ENDPOINT" != "true" ]]; then
  pass "Public endpoint closed ($ENVIRONMENT is Private Endpoint only — no public probe)"
elif [[ -z "$HOSTNAME_DEFAULT" ]]; then
  fail "Default hostname: not resolvable from the Web App resource, cannot probe public endpoint"
else
  E2E_TOKEN=""
  if [[ "$EXPECTED_AUTH" == true ]]; then
    # Authenticated as the end-to-end test client: client-credentials grant
    # with the credentials the template stored in the vault. The secret is
    # never printed; only the outcome is.
    E2E_TENANT=$(az keyvault secret show --vault-name "$KV" -n e2e-tenant-id     --query value -o tsv 2>/dev/null || echo "")
    E2E_CLIENT=$(az keyvault secret show --vault-name "$KV" -n e2e-client-id     --query value -o tsv 2>/dev/null || echo "")
    E2E_SECRET=$(az keyvault secret show --vault-name "$KV" -n e2e-client-secret --query value -o tsv 2>/dev/null || echo "")
    E2E_SCOPE=$(az keyvault secret show  --vault-name "$KV" -n e2e-scope         --query value -o tsv 2>/dev/null || echo "")
    if [[ -z "$E2E_TENANT" || -z "$E2E_CLIENT" || -z "$E2E_SECRET" || -z "$E2E_SCOPE" ]]; then
      fail "E2E credentials: could not read e2e-* secrets from $KV (missing, or no Get permission)"
    else
      E2E_TOKEN=$(curl -s --max-time 15 -X POST \
        "https://login.microsoftonline.com/${E2E_TENANT}/oauth2/v2.0/token" \
        -d grant_type=client_credentials -d "client_id=${E2E_CLIENT}" -d "scope=${E2E_SCOPE}" \
        --data-urlencode "client_secret=${E2E_SECRET}" 2>/dev/null | jq -r '.access_token // empty')
      if [[ -z "$E2E_TOKEN" ]]; then
        fail "E2E token: client-credentials grant returned no access token"
      else
        pass "E2E token acquired for scope ${E2E_SCOPE}"
      fi
    fi
  fi

  probe_host "$HOSTNAME_DEFAULT"
  [[ -n "$FQDN" ]] && probe_host "$FQDN"
fi
echo "::endgroup::"

# ── Summary ───────────────────────────────────────────────────────────────────
emit_summary

if [[ ${#FAILURES[@]} -gt 0 ]]; then
  echo
  echo "FAILED: ${#FAILURES[@]} of $((${#PASSES[@]} + ${#FAILURES[@]})) checks"
  exit 1
fi

echo
echo "OK: all ${#PASSES[@]} checks passed."
