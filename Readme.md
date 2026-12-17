# cli-ibm-setup

`ibm_onboarding.sh` prepares an IBM Cloud account for onboarding into Cisco Multicloud Defense
(MCD). It creates a service ID, its access policies in one resource group and an API key for the
MCD controller. At the end it prints the three values you enter in MCD when you add the IBM
Cloud account.

Only API-key mode is supported. Trusted-profile mode is not available yet.

## Prerequisites

* The `ibmcloud` CLI, logged in to the target account, with the `vpc-infrastructure` (`is`)
  plugin, and `jq`. [IBM Cloud Shell](https://cloud.ibm.com/shell) has all of them preinstalled.
* IAM permissions for the user who runs the script:
  * account-level IAM administration: Administrator on **IAM Identity Service** (service IDs and
    API keys) and on **IAM Access Management** (custom role, access policies, authorization);
  * at least Editor on **VPC Infrastructure Services** (`is`) across the whole account, because the
    load balancer to VPC authorization is account-wide, and you can only grant access you hold;
  * Administrator on `is` and on **Transit Gateway** (`transit`) in the resource group, so that their
    roles can be granted to the service ID;
  * with `-c`, permission to create resource groups (Administrator on All Account Management
    services).

  The uninstaller needs Administrator on `is` across the account, because deleting the
  authorization requires Administrator on its target service. In practice both are run by the
  account owner or an account Administrator. The minimum set is not yet confirmed.
* If public catalog visibility is turned off in the account, the service ID also needs Viewer on
  Catalog Management. Grant that separately.

## Usage

```bash
bash <(curl -sSL https://raw.githubusercontent.com/valtix-security/cli-ibm-setup/main/ibm_onboarding.sh)
# or
./ibm_onboarding.sh [-p <prefix>] [-g <rg-name> [-c]] [-o <file>] [-S] [-n] [--allow-admin-fallback]
```

| Flag | Default | Description |
|---|---|---|
| `-p <prefix>` | `ciscomcd` | Prefix for the service ID, API key and custom role. It is lowercased, then must start with a letter and hold up to 24 letters, digits or `-`; anything else is rejected. |
| `-g <rg-name>` | numbered list | The resource group MCD manages. Without `-g`, the script lists the groups and asks you to pick one. |
| `-c` | off | Create the `-g` resource group if it does not exist. |
| `-m <mode>` | `apikey` | Credential mode. Only `apikey` is accepted; `trusted-profile` is not supported yet. |
| `-i <iam_id>` | none | Reserved for trusted-profile mode; rejected today. |
| `-o <file>` | none | Write the API key to `<file>` with mode 600 instead of printing it. The file must not already exist. |
| `-S` | off | Skip the self-check login with the new key. |
| `-n` | off | Dry run. The read-only lookups run; every create command, and every policy body, is printed but not run. No key, file or uninstaller is written. |
| `--allow-admin-fallback` | off | If the custom role cannot be created, grant **Administrator** on `is` in the resource group instead. See below. |
| `-h` | | Help. |

`IBM_SELFCHECK_TIMEOUT` (seconds, default 120) sets how long the self-check retries.

## What it creates

The steps run in this order. Each one reuses what already exists.

| Step | Object | Reuse check |
|---|---|---|
| 0 | (none) Reads the account ID (32 hex), the logged-in user and the `is` role catalogue | |
| 1 | Resource group `<rg-name>` (only with `-c`) | the group exists by name; it must be ACTIVE and in this account. A lookup error other than "not found" stops the run. |
| 2 | Service ID `<prefix>-controller` | exact-name match; the run stops if more than one service ID has the name |
| 3 | Custom role `<Prefix>VNIIPSpoofing`, display name `<prefix> VNI IP Spoofing`, on `is`, with the single action `is.virtual-network-interface.virtual-network-interface.manage-ip-spoofing` | name match. The run stops if the existing role has any other actions. |
| 4 | Policy: `is` Editor, Operator, IP Spoofing Operator and the custom role, in the resource group | roles already granted on exactly that resource, compared by role CRN |
| 5 | Policy: `transit` Editor in the resource group | same |
| 6 | Policy: Viewer on the resource group itself | same |
| 7 | Authorization: `is` load-balancer to `is` vpc, Editor (account-wide) | an existing authorization whose source is exactly {this account, `is`, `load-balancer`} and target exactly {this account, `is`, `vpc`}, with Editor. One narrowed to a resource group or resource, or from another account, is not reused. |
| 9 | API key `<prefix>-controller-key-<UTC yyyymmddHHMMSS>` | none: every run makes a new key |
| 10 | Self-check: logs in with the new key in a throwaway CLI home (sharing your installed plugins) and lists VPCs in the resource group. It retries while IAM propagates. | a failure is only a warning |

Step 8 (trust link) belongs to trusted-profile mode and is skipped.

In the role name, a `-` in the prefix becomes `X` (`cisco-mcd` gives `CiscoXmcdVNIIPSpoofing`), so
different prefixes never share a role. Policies are created from a JSON body (`--file`) that names
every role by its CRN, so the custom role is never matched by display name.

Re-runs never weaken or rewrite a grant. If a policy on the same resource lacks some roles,
the script creates a new policy with only the missing roles. If a policy grants extra roles,
or the service ID has policies on other resources, the script reports them and leaves them in place.

The `is` Editor role across the whole resource group is a deliberate trade-off. MCD creates
VPC resources in that group, and it must pass the group on every create, or the policies deny
the request.

### Admin fallback

By default, the run stops if the custom role cannot be created (for example, the account has reached
its custom role limit). With `--allow-admin-fallback`, it instead grants Administrator on `is` in the
resource group, in a policy of its own, and prints a warning that this is broader than MCD needs. The
uninstaller removes that policy on its own line. Replace it with the custom role when you can.

### CLI output

The list commands (`account show`, `target`, `resource group(s)`, `service-ids`, `service-policies`,
`authorization-policies`, `service-api-keys`) document only text output, so the script parses their
text. JSON is used only where the CLI reference documents `--output`: `iam roles`, `role-create`,
`service-policy` and `service-policy-create`, `authorization-policy` and `authorization-policy-create`.
Policies are read and written with `--api-version v1`.

## Output

The values are printed only after every step up to the key has succeeded:

```
IBM Account ID      : <account-id>
Resource Group ID   : <rg-id>
API Key             : <api-key>     (or: written to <file> (mode 600))
```

Enter them in MCD as the account ID, the resource group ID and the API key. **The API key cannot
be retrieved again.** To rotate it, re-run the script for a new key, update it in MCD, then delete
the old key in MCD and in IBM Cloud (`ibmcloud iam service-api-key-delete <key-name> <service-id>`).
Each run warns when the service ID already has 5 or more keys.

The key is created into a temporary file (mode 600, under `$HOME`) and never appears on a
command line. That file is removed when the script exits.

## Failure and the API key

The API key is created last. If any earlier step fails, the script prints the error and exits 1,
and no key exists. If the key create itself, or any step before the key is handed to you, fails,
the script deletes the key and removes the `-o` file before it exits. In every failure case it prints
no credentials.

The key counts as handed to you once the `-o` file is written or the final block is printed. After
that, the script never deletes it: stopping it during the self-check (Ctrl-C) keeps the key.

**There is no automatic rollback of the other objects. The uninstaller is the recovery path.**

## Uninstalling

Each run writes `delete-ibm-cisco-mcd-setup-<timestamp>.sh` to the current directory. The script
rewrites it after every successful create, so a run that fails partway still leaves an accurate
uninstaller. If an object was created but its ID could not be read, the uninstaller still lists it,
by name or as a manual step. It lists only what that run created; anything that already existed and
was reused is never deleted. The deletes run in this order:

1. the API key;
2. the access policies (including the admin-fallback policy);
3. the authorization;
4. the custom role, only if no remaining policy of the service ID uses it (policies of other
   subjects are not checked);
5. the service ID;
6. the resource group, only if created with `-c` and it still has the recorded ID (IBM refuses to
   delete a group that is not empty).

Run it with `-n` to see what it would delete. When every step succeeds, it removes itself. If a step
fails, it reports the failure, keeps going, and exits 1. The CLI reference does not document
deleting a custom role. If that step fails, delete the role in the console, under
Manage > Access (IAM) > Roles.

A second run that reused everything writes an uninstaller that deletes only its own API key. Run the
newest uninstaller first and the oldest last: the one that created the service ID deletes it, and
with it every key on it, including keys from later runs that MCD may still use.

In IBM Cloud Shell, files are removed after an hour of inactivity or when the session restarts, so
download the uninstaller.
