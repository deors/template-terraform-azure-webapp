## Troubleshooting

Issues with the Azure resources this template creates. Problems with the
provisioning pipeline itself — GitHub Actions, Terraform remote state, or
OIDC/Entra login to Azure — are documented by the platform:
[workshop-platform-eng troubleshooting](https://deors.github.io/workshop-platform-eng/troubleshooting/).

### Checkov fails on `prod` but passed on `dev`/`staging`

Intended. `prod` is scanned against `.checkov.yaml`; `dev` and `staging` use
`.checkov.nonprod.yaml`, which additionally skips three prod-only baselines:

| Check | Why it's skipped for non-prod |
|-------|-------------------------------|
| `CKV_AZURE_212` | Minimum instances for failover — dev/staging start at 1 worker |
| `CKV_AZURE_222` | Public network access disabled — dev keeps the public endpoint open for runner smoke tests |
| `CKV_AZURE_225` | App Service Plan zone redundancy — only prod is zone-redundant |

Both configs skip a further set in every environment: the runtime-version
checks (`CKV_AZURE_80`/`81`/`82`/`84`, all managed by the container image
rather than by site config), `CKV_AZURE_88` (Azure Files) and `CKV_AZURE_17`
(client certificates — inbound traffic arrives through the Private Endpoint).
The non-prod file also skips `CKV_AZURE_42`/`CKV_AZURE_110` (Key Vault purge
protection, enabled in prod only). Each entry carries its rationale inline in
the file.

If you add a skip, put it in both files with a comment explaining why and a
tracking reference.

### Checkov fails when scanning `terraform/modules` directly

Expected, and not a real finding. With no caller, Checkov evaluates the module
*defaults*, which are deliberately non-prod-shaped (single worker, no zone
redundancy), so the strict baseline fails checks that every actual deployment
satisfies. Always scan an environment directory — the modules are assessed
three times that way, each under its real configuration.

### `tofu apply` fails with `Insufficient privileges to complete the operation` on `azuread_app_role_assignment`

The end-to-end test client is assigned to the API's `E2E.Access` role, and
that Graph call needs `AppRoleAssignment.ReadWrite.All` plus
`Application.Read.All` on the identity running Terraform, with admin consent.
`Application.ReadWrite.OwnedBy` alone covers the registrations, secrets and
redirect URIs but not assignments. Grant the two permissions with admin
consent and re-run the apply; every other resource is already in place.

### Users see `AADSTS50105: The signed in user is not assigned to a role for the application`

Intended: the enterprise application requires assignment. An owner of
`app-<app>-<env>` (or a directory administrator) assigns the person under
Entra ID → Enterprise applications → `app-<app>-<env>` → Users and groups, or
with `scripts/manage-app-access.sh <app> <env> add <user>`. No Terraform change is
involved.

### An unassigned user can still sign in

Check the role, not the gate: Entra exempts **Global Administrators** from the
assignment requirement by design, so an administrator gets in whether assigned
or not. Test refusal with an account that holds no directory role. Also check
`appRoleAssignmentRequired` is `true` on the enterprise application and that
no group the user belongs to is assigned; `scripts/manage-app-access.sh <app>
<env> list` shows every assignment.

### Assigned users see "Need admin approval" (`AADSTS90094`) after signing in

The assignment worked; consent is missing. Sign-in requests the `openid profile
email` scopes, and the tenant's consent settings do not let people consent to
this application themselves. Administrators can, which is why an administrator
signs in without seeing it. The template makes no assumption about those
settings and grants nothing.

An administrator who can grant tenant-wide admin consent does it once per
environment, for everyone:

```bash
APP_SP=$(az ad sp list --filter "displayName eq 'app-<app>-<env>'" --query '[0].id' -o tsv)
GRAPH_SP=$(az ad sp show --id 00000003-0000-0000-c000-000000000000 --query id -o tsv)
az rest --method POST --url https://graph.microsoft.com/v1.0/oauth2PermissionGrants \
  --body "{\"clientId\":\"$APP_SP\",\"consentType\":\"AllPrincipals\",\"resourceId\":\"$GRAPH_SP\",\"scope\":\"openid profile email\"}"
```

It takes effect at the next sign-in. The grant belongs to the registration, so a
teardown removes it, and a re-provisioned environment needs it again. Who may
sign in is still decided by the assignment.

### The enterprise application does not appear in the portal

The Enterprise applications list filters on "Application type: Enterprise
Applications" by default, which only shows service principals carrying a
specific tag. The template sets that tag; for a stack provisioned before it
did, switch the filter to "All applications", and make sure you are looking at
the tenant that hosts the application, not your home tenant.

### A user from outside the tenant cannot sign in (`AADSTS50020` or `AADSTS700016`)

Intended: the app registration is single-tenant. External people need a guest
invitation to the tenant first (Entra ID → Users → New user → Invite external
user), and an assignment afterwards like anyone else.

### Sign-in fails with `AADSTS7000215: Invalid client secret` or the app returns `401` for every request

App Service reads the client secret through the Key Vault reference in
`MICROSOFT_PROVIDER_AUTHENTICATION_SECRET`. Check, in this order:

1. The secret `easyauth-client-secret` exists in `kv-<app>-<env>`.
2. The Web App's user-assigned identity has an access policy with `Get` on
   secrets (the `webapp` module creates it from `key_vault_id`).
3. `az webapp config appsettings list` shows the reference resolved — an
   unresolved reference is reported under *Configuration* in the portal with
   the reason.

### Re-provisioning fails because the Key Vault name is taken

A deleted vault stays soft-deleted for the retention period with its name
reserved. The `azurerm` provider runs with
`recover_soft_deleted_key_vaults = true`, so after a `tofu destroy`, which
removes the vault's access policies and secrets first, the next apply recovers
it transparently (when the group was deleted without a destroy, see the next
entry). If the vault was deleted from another subscription or tenant,
or the soft-deleted entry is corrupt, list and purge it (not possible in prod,
where purge protection is on — wait out the retention period or pick another
`app_name`):

```bash
az keyvault list-deleted --query "[].{name:name,location:properties.location}" -o table
az keyvault purge --name kv-<app>-<env> --location <location>
```

### Re-provisioning fails with `already exists` on Key Vault access policies or secrets

When the resource group was deleted without `tofu destroy` (by hand, or by a
teardown that skipped its destroy), the vault went into soft delete with its
access policies, secrets and certificate still in it. Re-provisioning with the
same `app_name` recovers the vault with all of them, and the apply fails on
each one the template creates:

```
Error: a resource with the ID ".../vaults/kv-<app>-<env>/objectId/<object-id>" already exists - to be managed via Terraform this resource needs to be imported into the State. ... "azurerm_key_vault_access_policy"
Error: a resource with the ID "https://kv-<app>-<env>.vault.azure.net/secrets/easyauth-client-secret/<version>" already exists - ... "azurerm_key_vault_secret"
```

The template cannot adopt them: the vault only reappears during the apply, so
the plan has nothing to import. Remove what the template owns from the
recovered vault, then run a new plan and apply (the failed run's saved plan is
stale). Application secrets created outside Terraform do not conflict; keep
them.

Delete the secrets and the certificate first, while your access policy is
still there: the identity that provisioned the environment has one with
`Delete`; any other identity needs one first (`az keyvault set-policy --name
<vault> --object-id <your-object-id> --secret-permissions get list delete
--certificate-permissions get list delete`). The access policies go last:
the apply recreates the ones the template needs, and the recovered ones may
belong to identities that no longer exist.

```bash
VAULT=kv-<app>-<env>
for SECRET in easyauth-client-secret e2e-tenant-id e2e-client-id e2e-scope e2e-client-secret; do
  az keyvault secret delete --vault-name "$VAULT" --name "$SECRET"
done
# Only when the environment has a custom hostname (main_domain set)
az keyvault certificate delete --vault-name "$VAULT" --name custom-hostname

az keyvault show --name "$VAULT" --query "properties.accessPolicies[].objectId" -o tsv |
  while read -r OBJECT_ID; do
    az keyvault delete-policy --name "$VAULT" --object-id "$OBJECT_ID"
  done
```

The deleted secrets and certificate stay soft-deleted in the vault; the
provider recovers them when it creates them again and writes the new values.

### Entra app registrations linger after a teardown

Deleting the resource group removes the Web App and the vault, but the
registrations `app-<app>-<env>` and `app-<app>-<env>-e2e` live in the tenant
and are not part of any resource group. They are harmless but accumulate.
Remove them when the environment is gone for good:

```bash
az ad app list --display-name app-<app>-<env> --query "[].{name:displayName,appId:appId}" -o table
az ad app delete --id <appId>
```

### `tofu destroy` fails with `403` deleting the end-to-end client's service principal

`Application.ReadWrite.OwnedBy` deletes only the objects the identity owns.
Environments provisioned before the test client's service principal named
the deployer as its owner have an unowned one, so the destroy stops with
`Authorization_RequestDenied` and leaves `azuread_service_principal.e2e` and
`azuread_application_registration.e2e` in state. Run one `tofu apply` (it
only adds the owner), then destroy again.

### The plan fails to find the DNS zone for `main_domain`

The public zone is looked up by name, never created. "not found" means no
public Azure DNS zone named exactly `main_domain` exists in the subscription
(a private zone of that name does not count). If the name exists in more than
one resource group, the lookup is ambiguous: set
`dns_zone_resource_group_name` to the group holding the zone delegated from
the registrar.

### Certificate issuance fails with a CAA error

The ACME server refused to issue because a CAA record on the domain, or on a
parent of it, does not allow Let's Encrypt. Add a CAA record allowing
`letsencrypt.org` (`0 issue "letsencrypt.org"`) next to any existing ones, then
re-apply.

### Certificate issuance fails with `too many certificates` or `rateLimited`

Let's Encrypt production limits how many certificates are issued for the same
names within a week. Repeated create/destroy cycles on one app name reach it
quickly. Wait for the window the error names, or test against the staging
directory with
`acme_server_url = "https://acme-staging-v02.api.letsencrypt.org/directory"`
(its certificates are not publicly trusted). Set it before an environment is
created; switching an existing environment needs the ACME resources replaced
(`-replace` on `acme_registration` and `acme_certificate`).

### Certificate issuance fails on the DNS challenge

The challenge record `_acme-challenge.<app>.<env>` is written to the public
zone as the Azure CLI session running OpenTofu (`az login` locally, the
platform's login in CI). Check that the session is logged in to the zone's
subscription, that the identity can write records there, and that the zone is
the one delegated from the registrar: Let's Encrypt validates through public
DNS, so a zone nobody delegated to never answers. A failed run can leave the
challenge record behind; it is safe to delete.

### Creating the App Service certificate fails with `keyVaultSecret has an invalid value`

App Service imports a certificate from Key Vault only when the vault holds it
as PKCS#12 (PFX), content type `application/x-pkcs12`; a PEM certificate is
rejected with this message (extended code `51008`). The template stores the
certificate as PFX. Seeing the error means the environment was applied from
an older copy of the template that stored PEM: update `modules/webapp` in the
infrastructure repository from the template and re-apply. The certificate is
reissued with a key generated by the ACME provider and imported again.

### Binding the hostname fails with a domain verification error

App Service checks the `asuid.<app>.<env>` TXT record in public DNS before
it accepts the hostname, in every environment. Confirm that
`dig +short TXT asuid.<app>.<env>.<main_domain>` returns the app's
`customDomainVerificationId` (`az webapp show … --query
customDomainVerificationId`). Right after the record is created, a resolver
that cached a negative answer may need a few minutes; re-apply.

### `verify.sh` reports the bound certificate is not the vault's current one

The binding's thumbprint is compared with the current version of the
`custom-hostname` certificate in the environment's Key Vault. A mismatch means
a renewal imported a new version but the binding did not move to it, usually
because the apply stopped part-way; re-apply the environment. `expected 'NOT
IN VAULT'` means the vault could not be read: check that the identity running
`verify.sh` has certificate `Get` on the vault and can reach it.

### `verify.sh` reports the certificate close to expiry

Renewal happens on apply only. Re-run the provisioning (or `tofu apply`) for
the environment: within the renewal window the plan shows the certificate
being replaced, and the binding moves to the new one without downtime. A
refresh-only plan, such as a drift check, does not show a due renewal, so
re-apply on a schedule shorter than a third of the certificate's lifetime
rather than waiting for one.
