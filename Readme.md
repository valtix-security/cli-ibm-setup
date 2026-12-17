# cli-ibm-setup

`ibm_onboarding.sh` prepares an IBM Cloud account for onboarding into Cisco Multicloud Defense
(MCD). It creates a service ID, its access policies in one resource group and an API key for the
MCD controller. At the end it prints the three values you enter in MCD when you add the IBM
Cloud account.

Only API-key mode is supported. Trusted-profile mode is not available yet.

## Prerequisites

* The `ibmcloud` CLI, logged in to the target account, with the `vpc-infrastructure` (`is`)
  plugin. [IBM Cloud Shell](https://cloud.ibm.com/shell) has both, and `jq`, preinstalled.
* `jq`.
* IAM permissions for the user running the script:
  * Administrator on **IAM Identity Service**, to create service IDs and API keys;
  * Administrator on **IAM Access Management**, to create the custom role, the access policies and
    the authorization;
  * Administrator on **VPC Infrastructure Services** (`is`) and **Transit Gateway** (`transit`) in
    the resource group, so that their roles can be granted to the service ID;
  * with `-c`, permission to create resource groups (Administrator on All Account Management
    services).

  In practice this is the account owner or an account Administrator. The minimum set is not yet
  confirmed.
* If public catalog visibility is turned off in the account, the service ID also needs Viewer on
  Catalog Management. Grant that separately.

## Usage

```bash
bash <(curl -sSL https://raw.githubusercontent.com/valtix-security/cli-ibm-setup/main/ibm_onboarding.sh)
# or
./ibm_onboarding.sh [-p <prefix>] [-g <rg-name> [-c]] [-o <file>] [-S] [-n]
```

| Flag | Default | Description |
|---|---|---|
| `-p <prefix>` | `ciscomcd` | Prefix for the service ID, API key and custom role names. It must start with a letter, and can hold up to 32 letters, digits or `-`. |
| `-g <rg-name>` | numbered list | The resource group MCD manages. Without `-g`, the script lists the groups and asks you to pick one. |
| `-c` | off | Create the `-g` resource group if it does not exist. |
| `-m <mode>` | `apikey` | Credential mode. Only `apikey` is accepted; `trusted-profile` is not supported yet. |
| `-i <iam_id>` | none | Reserved for trusted-profile mode; rejected today. |
| `-o <file>` | none | Write the API key to `<file>` with mode 600 instead of printing it. The file must not already exist. |
| `-S` | off | Skip the self-check login with the new key. |
| `-n` | off | Dry run. The read-only lookups run, and every create command is printed but not run. No key, file or uninstaller is written. |
| `-h` | | Help. |

## What it creates

The steps run in this order. Each one reuses what already exists.

| Step | Object | Reuse check |
|---|---|---|
| 0 | (none) Reads the account ID (32 hex) and the logged-in user | |
| 1 | Resource group `<rg-name>` (only with `-c`) | the group exists by name; it must be ACTIVE and in this account |
| 2 | Service ID `<prefix>-controller` | exact-name match; the run stops if more than one service ID has the name |
| 3 | Custom role `<Prefix>VNIIPSpoofing` ("VNI IP Spoofing") on `is`, with action `is.virtual-network-interface.virtual-network-interface.manage-ip-spoofing` | name match; warns if its actions differ |
| 4 | Policy: `is` Editor, Operator, IP Spoofing Operator, VNI IP Spoofing in the resource group | roles already granted on exactly that resource |
| 5 | Policy: `transit` Editor in the resource group | same |
| 6 | Policy: Viewer on the resource group itself | same |
| 7 | Authorization: `is` load-balancer to `is` vpc, Editor (account-wide) | an existing authorization with the same source, target and role |
| 9 | API key `<prefix>-controller-key-<UTC yyyymmddHHMMSS>` | none: every run makes a new key |
| 10 | Self-check: logs in with the new key in a throwaway CLI home and lists VPCs in the resource group. It retries for up to 2 minutes while IAM propagates. | a failure is only a warning |

Step 8 (trust link) belongs to trusted-profile mode and is skipped.

Re-runs never weaken or rewrite a grant. If a policy on the same resource lacks some roles,
the script creates a new policy with only the missing roles. If a policy grants extra roles,
the script reports them and leaves them in place.

The `is` Editor role across the whole resource group is a deliberate trade-off. MCD creates
VPC resources in that group, and it must pass the group on every create, or the policies deny
the request.

## Output

The values are printed only after every step has succeeded:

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
and no key exists. If the key create itself, or any step after it, fails, the script deletes the
key before it exits. In every failure case it prints no credentials.

There is no automatic rollback of the other objects. Run the uninstaller to remove them.

## Uninstalling

Each run writes `delete-ibm-cisco-mcd-setup-<timestamp>.sh` to the current directory. The script
rewrites it after every successful create, so a run that fails partway still leaves an accurate
uninstaller. It lists only what that run created; anything that already existed and was reused is
never deleted. The deletes run in this order:

1. the API key;
2. the access policies;
3. the authorization;
4. the custom role;
5. the service ID;
6. the resource group (only if created with `-c`; IBM refuses to delete a group that is not empty).

Run it with `-n` to see what it would delete. When every step succeeds, it removes itself. If a step
fails, it reports the failure, keeps going, and exits 1. The CLI reference does not document
deleting a custom role. If that step fails, delete the role in the console, under
Manage > Access (IAM) > Roles.

A second run that reused everything writes an uninstaller that deletes only its own API key. In IBM
Cloud Shell, the current directory is temporary, so copy the uninstaller somewhere safe.
