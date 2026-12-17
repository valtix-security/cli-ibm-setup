#!/usr/bin/env bash
# Prepare an IBM Cloud account for onboarding into Cisco Multicloud Defense (MCD).
# Creates a service ID, a custom role, access policies scoped to one resource group,
# an LB->VPC authorization and, last, an API key. See Readme.md.
set -euo pipefail
umask 077

PROG="ibm_onboarding.sh"
PREFIX="ciscomcd"
RG_NAME=""
CREATE_RG=0
MODE="apikey"
MCD_IAM_ID=""
OUT_FILE=""
DRY_RUN=0
SELF_CHECK=1
ALLOW_ADMIN=0

ACCOUNT_ID_RE='^[a-f0-9]{32}$'
SELF_CHECK_SECS="${IBM_SELFCHECK_TIMEOUT:-120}"
SELF_CHECK_INTERVAL=10
KEY_WARN_COUNT=5
TS="$(date -u +%Y%m%d%H%M%S)"
UNINSTALLER="$PWD/delete-ibm-cisco-mcd-setup-$TS.sh"

usage() {
    cat <<EOF
Usage: $PROG [options]

Prepares an IBM Cloud account for Cisco Multicloud Defense: a service ID, its access
policies in one resource group, and an API key for the MCD controller.

  -p <prefix>   Name prefix: lowercase letters, digits and '-', up to 24 (default: ciscomcd)
  -g <rg-name>  Resource group MCD manages (default: choose from a numbered list)
  -c            Create the resource group given with -g if it does not exist
  -m <mode>     Credential mode. Only "apikey" is supported (default: apikey)
  -i <iam_id>   MCD identity to trust (trusted-profile mode only; not supported yet)
  -o <file>     Write the API key to <file> (mode 600) instead of printing it
  -S            Skip the self-check login with the new key
  -n            Dry run: run read-only lookups, print every change, change nothing
  --allow-admin-fallback
                If the custom role cannot be created, grant Administrator on VPC
                Infrastructure in the resource group instead (broader than needed)
  -h            This help
EOF
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

show_cmd() {
    local tag="$1"
    shift
    printf '%s ibmcloud' "$tag"
    printf ' %q' "$@"
    printf '\n'
}

# Text-output parsers for the list commands, which document no JSON output.
ids_from_listing() {
    sed -nE 's/^[[:space:]]*(Policy[[:space:]]+)?ID:[[:space:]]+([^[:space:]]+).*/\2/p'
}

# Prints field $2-pattern tokens of rows that also hold the exact token $1.
rows_with_token() {
    awk -v want="$1" -v pat="$2" '{
        hit = 0; id = ""
        for (i = 1; i <= NF; i++) { if ($i == want) hit = 1; if ($i ~ pat) id = $i }
        if (hit && id != "") print id
    }'
}

is_json() {
    local want="$1" text="$2"
    jq -e --arg t "$want" 'type == $t' >/dev/null 2>&1 <<<"$text"
}

# Read-only ibmcloud call: always runs, output in RUN_OUT, stderr in RUN_ERR.
RUN_OUT=""
RUN_ERR=""
ro() {
    local errf rc=0
    show_cmd "[read]" "$@"
    errf="$(mktemp "$WORK_DIR/err.XXXXXX")"
    RUN_OUT="$(ibmcloud "$@" 2>"$errf" </dev/null)" || rc=$?
    RUN_ERR="$(cat "$errf")"
    rm -f "$errf"
    return "$rc"
}

# Mutating ibmcloud call that returns its status. Printed only in dry run.
RW_HIDE_STDOUT=0
rw_try() {
    local errf rc=0
    if [[ "$DRY_RUN" == 1 ]]; then
        show_cmd "[dry-run] would run:" "$@"
        RUN_OUT=""
        RUN_ERR=""
        return 0
    fi
    show_cmd "[write]" "$@"
    errf="$(mktemp "$WORK_DIR/err.XXXXXX")"
    RUN_OUT="$(ibmcloud "$@" 2>"$errf" </dev/null)" || rc=$?
    RUN_ERR="$(cat "$errf")"
    rm -f "$errf"
    if [[ "$rc" != 0 ]]; then
        if [[ "$RW_HIDE_STDOUT" == 1 ]]; then
            printf '%s\n' "$RUN_ERR" >&2
        else
            printf '%s\n%s\n' "$RUN_OUT" "$RUN_ERR" >&2
        fi
    fi
    return "$rc"
}

# Mutating ibmcloud call that aborts the run on failure.
rw() {
    local rc=0
    rw_try "$@" || rc=$?
    [[ "$rc" == 0 ]] || die "ibmcloud $1 $2 failed (exit $rc)"
}

# ---------------------------------------------------------------------------
# Uninstaller: rewritten after every successful create, so a partial run always
# leaves an accurate one. Entries are emitted by rank (key first, RG last).
# ---------------------------------------------------------------------------
UNDO_RANK=()
UNDO_LINE=()
SUMMARY=()

record_created() {
    local rank="$1" desc="$2"
    shift 2
    local line
    line="$(printf '%q ' step "$desc" "$@")"
    UNDO_RANK+=("$rank")
    UNDO_LINE+=("$line")
    SUMMARY+=("created: ${desc#Delete }")
    write_uninstaller
}

# A created object whose ID could not be read: record it for manual removal, then stop.
record_unknown_and_die() {
    local rank="$1" what="$2" hint="$3"
    record_created "$rank" "Delete $what (ID unknown)" manual "remove $what by hand: $hint"
    die "$what was created but its ID could not be read; the uninstaller lists it for manual removal"
}

forget_created() {
    local desc="$1" i
    for i in "${!UNDO_LINE[@]}"; do
        if [[ "${UNDO_LINE[$i]}" == *"$(printf '%q' "$desc")"* ]]; then
            unset 'UNDO_LINE[i]' 'UNDO_RANK[i]'
        fi
    done
    write_uninstaller
}

write_uninstaller() {
    [[ "$DRY_RUN" == 1 ]] && return 0
    local tmp rank i idx
    local -a order=("${!UNDO_LINE[@]}")
    tmp="$UNINSTALLER.tmp"
    {
        cat <<'EOF'
#!/usr/bin/env bash
# Generated by ibm_onboarding.sh. Removes only what that run created. -n: dry run.
set -uo pipefail
DRY=0
[[ "${1:-}" == "-n" ]] && DRY=1
FAILED=0
step() {
    local desc="$1"
    shift
    echo "$desc"
    if [[ "$DRY" == 1 ]]; then
        printf '  would run:'; printf ' %q' "$@"; printf '\n'
        return 0
    fi
    if ! "$@"; then
        echo "  FAILED: $desc" >&2
        FAILED=1
    fi
}
manual() {
    echo "  MANUAL: $1" >&2
    FAILED=1
}
policy_ids() {
    ibmcloud iam service-policies "$1" -f --api-version v1 </dev/null 2>/dev/null |
        sed -nE 's/^[[:space:]]*(Policy[[:space:]]+)?ID:[[:space:]]+([^[:space:]]+).*/\2/p'
}
role_in_use() {
    local sid="$1" crn="$2" pid
    while IFS= read -r pid; do
        [[ -n "$pid" ]] || continue
        if ibmcloud iam service-policy "$sid" "$pid" --output JSON --api-version v1 -f </dev/null 2>/dev/null |
            jq -e --arg c "$crn" 'any(.roles[]?; .role_id == $c)' >/dev/null 2>&1; then
            return 0
        fi
    done < <(policy_ids "$sid")
    return 1
}
role_delete() {
    local name="$1" id="$2" crn="$3" sid="$4" roles
    if [[ -z "$id" ]]; then
        roles="$(ibmcloud iam roles --service is --output JSON </dev/null 2>/dev/null)"
        id="$(jq -r --arg n "$name" '[(.custom_roles // [])[] | select(.name == $n)][0].id // empty' <<<"$roles" 2>/dev/null)"
        crn="$(jq -r --arg n "$name" '[(.custom_roles // [])[] | select(.name == $n)][0].crn // empty' <<<"$roles" 2>/dev/null)"
        if [[ -z "$id" ]]; then
            echo "  Custom role $name not found; nothing to delete."
            return 0
        fi
    fi
    if [[ -n "$crn" ]] && role_in_use "$sid" "$crn"; then
        echo "  Kept: a policy of $sid still uses custom role $name."
        return 0
    fi
    echo "  Only the policies of $sid were checked for use of $name."
    if ! ibmcloud iam role-delete "$id" -f </dev/null; then
        echo "  Delete custom role $name in the console (Manage > Access (IAM) > Roles)." >&2
        return 1
    fi
}
rg_delete() {
    local name="$1" id="$2" cur
    cur="$(ibmcloud resource group "$name" --id </dev/null 2>/dev/null | awk 'NF { last = $1 } END { print last }')"
    if [[ -n "$id" && "$cur" != "$id" ]]; then
        echo "  Skipped: resource group $name now has ID '${cur:-none}', not $id."
        return 0
    fi
    if ! ibmcloud resource group-delete "$name" -f </dev/null; then
        echo "  Resource group $name was not deleted; it is probably not empty." >&2
        return 1
    fi
}
EOF
        for rank in 1 2 3 4 5 6 7; do
            for ((i = ${#order[@]} - 1; i >= 0; i--)); do
                idx="${order[$i]}"
                if [[ "${UNDO_RANK[$idx]}" == "$rank" ]]; then
                    printf '%s\n' "${UNDO_LINE[$idx]}"
                fi
            done
        done
        cat <<'EOF'
if [[ "$DRY" == 1 ]]; then exit 0; fi
if [[ "$FAILED" != 0 ]]; then
    echo "Some steps failed or need manual action; fix them and re-run this script." >&2
    exit 1
fi
echo "Uninstall complete."
rm -f -- "$0"
EOF
    } >"$tmp"
    chmod 700 "$tmp"
    mv -f -- "$tmp" "$UNINSTALLER"
}

# ---------------------------------------------------------------------------
# Exit handling: remove temp files; until the key is handed to the user, a
# failed run deletes the key and the -o file.
# ---------------------------------------------------------------------------
WORK_DIR=""
KEY_FILE=""
KEY_NAME=""
KEY_CREATED=0
KEY_ATTEMPTED=0
KEY_HANDED=0
OUT_CREATED=0
SUCCESS=0
SID=""

remove_secret_file() {
    local f="$1"
    [[ -n "$f" && -e "$f" ]] || return 0
    if command -v shred >/dev/null 2>&1; then
        shred -u -- "$f" 2>/dev/null || rm -f -- "$f"
    else
        rm -f -- "$f"
    fi
}

key_listed() {
    local listing
    listing="$(ibmcloud iam service-api-keys "$SID" -f </dev/null 2>/dev/null)" || return 2
    [[ -n "$(rows_with_token "$KEY_NAME" '^ApiKey-' <<<"$listing")" ]]
}

delete_unfinished_key() {
    local del_cmd rc=0
    del_cmd="ibmcloud iam service-api-key-delete $KEY_NAME $SID -f"
    if [[ "$KEY_CREATED" != 1 ]]; then
        key_listed || rc=$?
        if [[ "$rc" == 1 ]]; then
            return 0
        elif [[ "$rc" == 2 ]]; then
            echo "A key named $KEY_NAME may exist on $SID; could not list keys to check." >&2
            echo "Check with: ibmcloud iam service-api-keys $SID; delete with: $del_cmd" >&2
            return 0
        fi
    fi
    echo "Deleting API key $KEY_NAME because the run did not finish" >&2
    if ibmcloud iam service-api-key-delete "$KEY_NAME" "$SID" -f </dev/null >/dev/null 2>&1; then
        forget_created "Delete API key $KEY_NAME"
        echo "API key $KEY_NAME deleted; no credentials were issued." >&2
    elif [[ "$KEY_CREATED" == 1 ]]; then
        echo "Could not delete API key $KEY_NAME; the uninstaller lists it, or run: $del_cmd" >&2
    else
        echo "Could not delete API key $KEY_NAME; run: $del_cmd" >&2
    fi
}

on_exit() {
    local rc=$?
    set +e
    remove_secret_file "$KEY_FILE"
    if [[ "$SUCCESS" != 1 && "$DRY_RUN" != 1 && "$KEY_HANDED" != 1 ]]; then
        if [[ "$OUT_CREATED" == 1 ]]; then
            remove_secret_file "$OUT_FILE"
            echo "Removed $OUT_FILE." >&2
        fi
        [[ "$KEY_ATTEMPTED" == 1 ]] && delete_unfinished_key
    fi
    [[ -n "$WORK_DIR" ]] && rm -rf -- "$WORK_DIR"
    if [[ "$rc" != 0 && "$DRY_RUN" != 1 ]]; then
        if [[ "$KEY_HANDED" == 1 ]]; then
            echo "Stopped after the API key was issued; the key is valid and was kept." >&2
        elif [[ ${#UNDO_LINE[@]} -gt 0 ]]; then
            echo "Onboarding failed. Remove what this run created with: $UNINSTALLER" >&2
        else
            echo "Onboarding failed before anything was created." >&2
        fi
    fi
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
args=()
for a in "$@"; do
    case "$a" in
        --allow-admin-fallback) ALLOW_ADMIN=1 ;;
        --help) args+=(-h) ;;
        --*) usage >&2; die "unknown option $a" ;;
        *) args+=("$a") ;;
    esac
done
set -- "${args[@]+"${args[@]}"}"

while getopts ":hp:g:cm:i:o:Sn" opt; do
    case "$opt" in
        h) usage; exit 0 ;;
        p) PREFIX="$OPTARG" ;;
        g) RG_NAME="$OPTARG" ;;
        c) CREATE_RG=1 ;;
        m) MODE="$OPTARG" ;;
        i) MCD_IAM_ID="$OPTARG" ;;
        o) OUT_FILE="$OPTARG" ;;
        S) SELF_CHECK=0 ;;
        n) DRY_RUN=1 ;;
        :) usage >&2; die "option -$OPTARG needs a value" ;;
        *) usage >&2; die "unknown option -$OPTARG" ;;
    esac
done
shift $((OPTIND - 1))
[[ $# -eq 0 ]] || die "unexpected argument: $1"

case "$MODE" in
    apikey) ;;
    trusted-profile) die "trusted-profile mode is not supported yet; use -m apikey" ;;
    *) die "unknown mode '$MODE' (supported: apikey)" ;;
esac
[[ -z "$MCD_IAM_ID" ]] || die "-i is for trusted-profile mode, which is not supported yet"
PREFIX="${PREFIX,,}"
[[ "$PREFIX" =~ ^[a-z][a-z0-9-]{0,23}$ ]] ||
    die "prefix must start with a letter and hold up to 24 lowercase letters, digits or '-'"
[[ "$CREATE_RG" == 0 || -n "$RG_NAME" ]] || die "-c needs -g <rg-name>"
[[ "$SELF_CHECK_SECS" =~ ^[0-9]+$ ]] || die "IBM_SELFCHECK_TIMEOUT must be a number of seconds"
if [[ -n "$OUT_FILE" ]]; then
    [[ ! -e "$OUT_FILE" ]] || die "-o file $OUT_FILE already exists; choose a new path"
    [[ -d "$(dirname -- "$OUT_FILE")" && -w "$(dirname -- "$OUT_FILE")" ]] ||
        die "directory of -o file $OUT_FILE is not writable"
fi
[[ "$DRY_RUN" == 1 || -w "$PWD" ]] || die "current directory $PWD is not writable; the uninstaller is written there"

command -v ibmcloud >/dev/null 2>&1 || die "ibmcloud CLI not found (IBM Cloud Shell has it)"
command -v jq >/dev/null 2>&1 || die "jq not found"

WORK_DIR="$(mktemp -d "$HOME/.ibm-mcd-onboard.XXXXXX")"

SID_NAME="$PREFIX-controller"
# '-' becomes 'X' so that distinct prefixes give distinct alphanumeric role names.
ROLE_NAME="${PREFIX//-/X}"
ROLE_NAME="${ROLE_NAME^}VNIIPSpoofing"
ROLE_DISPLAY="$PREFIX VNI IP Spoofing"
ROLE_ACTION="is.virtual-network-interface.virtual-network-interface.manage-ip-spoofing"
KEY_NAME="$PREFIX-controller-key-$TS"
DESC="Cisco Multicloud Defense controller"

[[ "$DRY_RUN" == 1 ]] && echo "DRY RUN: read-only lookups run; nothing is created or changed."

# ---------------------------------------------------------------------------
# Step 0: context and role catalogue (read-only, before any write)
# ---------------------------------------------------------------------------
echo
echo "== Step 0: account context"
ACCOUNT_ID=""
if ro account show; then
    ACCOUNT_ID="$(sed -nE 's/^[[:space:]]*Account ID:[[:space:]]+([a-f0-9]{32}).*/\1/p' <<<"$RUN_OUT" | head -n 1)"
fi
REGION=""
CURRENT_USER=""
if ro target; then
    REGION="$(sed -nE 's/^[[:space:]]*Region:[[:space:]]+([a-z0-9-]+).*/\1/p' <<<"$RUN_OUT" | head -n 1)"
    CURRENT_USER="$(sed -nE 's/^[[:space:]]*User:[[:space:]]+([^[:space:]]+).*/\1/p' <<<"$RUN_OUT" | head -n 1)"
    if [[ -z "$ACCOUNT_ID" ]]; then
        ACCOUNT_ID="$(sed -nE 's/^[[:space:]]*Account:.*\(([a-f0-9]{32})\).*/\1/p' <<<"$RUN_OUT" | head -n 1)"
    fi
else
    die "ibmcloud is not logged in: $RUN_ERR"
fi
[[ "$ACCOUNT_ID" =~ $ACCOUNT_ID_RE ]] || die "could not read a 32-hex account ID from 'ibmcloud account show'"
echo "Account ID: $ACCOUNT_ID, logged in as: ${CURRENT_USER:-unknown}"

ro iam roles --service is --output JSON || die "cannot list roles for service is: $RUN_ERR"
ROLES_JSON="$RUN_OUT"
is_json object "$ROLES_JSON" || die "unexpected output from 'ibmcloud iam roles --service is --output JSON'"

builtin_crn() {
    jq -r --arg d "$1" \
        '[(.system_roles // [])[], (.service_roles // [])[] | select(.display_name == $d)][0].crn // empty' \
        <<<"$ROLES_JSON"
}
CRN_EDITOR="$(builtin_crn Editor)"
CRN_OPERATOR="$(builtin_crn Operator)"
CRN_VIEWER="$(builtin_crn Viewer)"
CRN_ADMIN="$(builtin_crn Administrator)"
CRN_IPSPOOF="$(builtin_crn "IP Spoofing Operator")"
for v in CRN_EDITOR CRN_OPERATOR CRN_VIEWER CRN_ADMIN CRN_IPSPOOF; do
    [[ -n "${!v}" ]] || die "role ${v#CRN_} not found for service is"
done

role_json="$(jq -c --arg n "$ROLE_NAME" '[(.custom_roles // [])[] | select(.name == $n)][0] // empty' <<<"$ROLES_JSON")"
ROLE_ID=""
ROLE_CRN=""
if [[ -n "$role_json" ]]; then
    jq -e --arg a "$ROLE_ACTION" '(.actions // []) == [$a]' >/dev/null <<<"$role_json" ||
        die "custom role $ROLE_NAME exists with actions $(jq -c '.actions // []' <<<"$role_json"), not [$ROLE_ACTION]; use another -p"
    ROLE_ID="$(jq -r '.id // empty' <<<"$role_json")"
    ROLE_CRN="$(jq -r '.crn // empty' <<<"$role_json")"
    [[ -n "$ROLE_CRN" ]] || die "cannot read the CRN of custom role $ROLE_NAME"
else
    clash="$(jq -r --arg d "$ROLE_DISPLAY" '[(.custom_roles // [])[] | select(.display_name == $d)][0].name // empty' <<<"$ROLES_JSON")"
    [[ -z "$clash" ]] || die "custom role $clash already uses display name '$ROLE_DISPLAY'; use another -p"
fi

# ---------------------------------------------------------------------------
# Step 1: resource group
# ---------------------------------------------------------------------------
rg_id_of() {
    awk 'NF { last = $1 } END { print last }' <<<"$1"
}

echo
echo "== Step 1: resource group"
if [[ -z "$RG_NAME" ]]; then
    ro resource groups || die "cannot list resource groups: $RUN_ERR"
    mapfile -t rg_names < <(sed -nE 's/^(.*[^[:space:]])[[:space:]]+[0-9a-f]{32}[[:space:]]+(true|false)([[:space:]].*)?$/\1/p' <<<"$RUN_OUT")
    [[ ${#rg_names[@]} -gt 0 ]] || die "no resource groups found; pass -g <name> -c to create one"
    for i in "${!rg_names[@]}"; do
        printf '%d) %s\n' "$i" "${rg_names[$i]}"
    done
    read -r -p "Resource group MCD manages [0-$((${#rg_names[@]} - 1))]: " sel || die "no selection"
    [[ "$sel" =~ ^[0-9]+$ ]] || die "invalid selection '$sel'"
    sel=$((10#$sel))
    [[ "$sel" -lt ${#rg_names[@]} ]] || die "invalid selection '$sel'"
    RG_NAME="${rg_names[$sel]}"
fi

RG_ID=""
if ro resource group "$RG_NAME" --id; then
    RG_ID="$(rg_id_of "$RUN_OUT")"
    [[ -n "$RG_ID" ]] || die "could not read the ID of resource group $RG_NAME"
    if ro resource group "$RG_NAME"; then
        rg_state="$(sed -nE 's/^[[:space:]]*State:[[:space:]]+([A-Za-z_]+).*/\1/p' <<<"$RUN_OUT" | head -n 1)"
        rg_acct="$(sed -nE 's/^[[:space:]]*Account ID:[[:space:]]+([a-f0-9]{32}).*/\1/p' <<<"$RUN_OUT" | head -n 1)"
        [[ -z "$rg_acct" || "$rg_acct" == "$ACCOUNT_ID" ]] ||
            die "resource group $RG_NAME belongs to another account"
        [[ -z "$rg_state" || "$rg_state" == "ACTIVE" ]] || die "resource group $RG_NAME is $rg_state"
    fi
    echo "Reusing resource group $RG_NAME ($RG_ID)"
    SUMMARY+=("reused: resource group $RG_NAME ($RG_ID)")
elif ! grep -qiE "not found|could not be found|does not exist" <<<"$RUN_OUT$RUN_ERR"; then
    die "cannot look up resource group $RG_NAME: $RUN_ERR"
elif [[ "$CREATE_RG" == 1 ]]; then
    rw resource group-create "$RG_NAME"
    if [[ "$DRY_RUN" == 1 ]]; then
        RG_ID="<new-resource-group-id>"
    else
        if ro resource group "$RG_NAME" --id; then RG_ID="$(rg_id_of "$RUN_OUT")"; fi
        if [[ -z "$RG_ID" ]]; then
            record_created 7 "Delete resource group $RG_NAME" rg_delete "$RG_NAME" ""
            die "resource group $RG_NAME was created but its ID could not be read"
        fi
        record_created 7 "Delete resource group $RG_NAME" rg_delete "$RG_NAME" "$RG_ID"
    fi
    echo "Resource group $RG_NAME: $RG_ID"
else
    die "resource group $RG_NAME not found (add -c to create it)"
fi

# ---------------------------------------------------------------------------
# Step 2: service ID
# ---------------------------------------------------------------------------
lookup_service_id() {
    SID=""
    ro iam service-ids --name "$SID_NAME" || die "cannot list service IDs: $RUN_ERR"
    local -a found
    mapfile -t found < <(rows_with_token "$SID_NAME" '^ServiceId-' <<<"$RUN_OUT")
    [[ ${#found[@]} -le 1 ]] ||
        die "${#found[@]} service IDs are named $SID_NAME; delete the extras or use another -p"
    [[ ${#found[@]} -eq 0 ]] || SID="${found[0]}"
}

echo
echo "== Step 2: service ID $SID_NAME"
SID_NEW=0
lookup_service_id
if [[ -n "$SID" ]]; then
    echo "Reusing service ID $SID_NAME ($SID)"
    SUMMARY+=("reused: service ID $SID_NAME ($SID)")
else
    rw iam service-id-create "$SID_NAME" -d "$DESC"
    SID_NEW=1
    if [[ "$DRY_RUN" == 1 ]]; then
        SID="<new-service-id>"
    else
        lookup_service_id
        if [[ -z "$SID" ]]; then
            SID="$SID_NAME"
            record_created 6 "Delete service ID $SID_NAME" ibmcloud iam service-id-delete "$SID_NAME" -f
            die "service ID $SID_NAME was created but its ID could not be read"
        fi
        record_created 6 "Delete service ID $SID_NAME" ibmcloud iam service-id-delete "$SID" -f
    fi
    echo "Service ID $SID_NAME: $SID"
fi

# ---------------------------------------------------------------------------
# Step 3: custom role for VNI IP spoofing (checked in step 0)
# ---------------------------------------------------------------------------
echo
echo "== Step 3: custom role $ROLE_NAME ('$ROLE_DISPLAY')"
ADMIN_FALLBACK=0
if [[ -n "$ROLE_CRN" ]]; then
    echo "Reusing custom role $ROLE_NAME ($ROLE_CRN)"
    SUMMARY+=("reused: custom role $ROLE_NAME")
else
    role_rc=0
    rw_try iam role-create "$ROLE_NAME" --display-name "$ROLE_DISPLAY" --service-name is \
        --actions "$ROLE_ACTION" --output JSON || role_rc=$?
    if [[ "$role_rc" != 0 ]]; then
        [[ "$ALLOW_ADMIN" == 1 ]] ||
            die "cannot create custom role $ROLE_NAME; re-run with --allow-admin-fallback to grant Administrator on is instead"
        ADMIN_FALLBACK=1
        warn "************************************************************************"
        warn "Custom role $ROLE_NAME could not be created. --allow-admin-fallback is set,"
        warn "so the service ID gets Administrator on VPC Infrastructure in $RG_NAME."
        warn "That is BROADER than MCD needs. Replace it with the custom role when possible."
        warn "************************************************************************"
    elif [[ "$DRY_RUN" == 1 ]]; then
        ROLE_CRN="<new-custom-role-crn>"
    else
        ROLE_ID="$(jq -r '.id // empty' 2>/dev/null <<<"$RUN_OUT" || true)"
        ROLE_CRN="$(jq -r '.crn // empty' 2>/dev/null <<<"$RUN_OUT" || true)"
        if [[ -z "$ROLE_ID" || -z "$ROLE_CRN" ]]; then
            record_created 5 "Delete custom role $ROLE_NAME" role_delete "$ROLE_NAME" "" "" "$SID"
            die "custom role $ROLE_NAME was created but its ID could not be read"
        fi
        record_created 5 "Delete custom role $ROLE_NAME" role_delete "$ROLE_NAME" "$ROLE_ID" "$ROLE_CRN" "$SID"
        echo "Custom role $ROLE_NAME: $ROLE_CRN"
    fi
fi

# ---------------------------------------------------------------------------
# Steps 4-6: access policies for the service ID, granted and compared by role CRN.
# Existing grants are never changed; missing roles are added in a new policy.
# ---------------------------------------------------------------------------
POLICIES_JSON="[]"
load_policies() {
    POLICIES_JSON="[]"
    if [[ "$SID_NEW" == 1 && "$DRY_RUN" == 1 ]]; then
        return 0
    fi
    ro iam service-policies "$SID" -f --api-version v1 || die "cannot list policies of $SID_NAME: $RUN_ERR"
    local -a pids
    local pid
    mapfile -t pids < <(ids_from_listing <<<"$RUN_OUT")
    for pid in "${pids[@]+"${pids[@]}"}"; do
        if ro iam service-policy "$SID" "$pid" --output JSON --api-version v1 -f && is_json object "$RUN_OUT"; then
            POLICIES_JSON="$(jq -c --argjson p "$RUN_OUT" '. + [$p]' <<<"$POLICIES_JSON")"
        else
            warn "cannot read policy $pid of $SID_NAME; it is not counted"
        fi
    done
}

attrs_json() {
    jq -c --arg acct "$ACCOUNT_ID" '[{name: "accountId", value: $acct}] + (to_entries | map({name: .key, value: .value}))' <<<"$1"
}

granted_role_ids() {
    jq -r --argjson want "$1" '
        .[]
        | ([.resources[]?.attributes[]? | {(.name): .value}] | add // {}) as $a
        | select(($a | del(.accountId)) == $want)
        | .roles[]?.role_id' <<<"$POLICIES_JSON" | sort -u
}

EXPECTED_WANTS=()
ALLOWED_ROLES=""
ensure_policy() {
    local step="$1" label="$2" want="$3"
    shift 3
    local -a missing=() extra=()
    local have r body_file body pid
    echo
    echo "== Step $step: policy $label"
    EXPECTED_WANTS+=("$want")
    have="$(granted_role_ids "$want")"
    for r in "$@"; do
        grep -Fxq -- "$r" <<<"$have" || missing+=("$r")
    done
    while IFS= read -r r; do
        [[ -z "$r" ]] && continue
        grep -Fxq -- "$r" <<<"$ALLOWED_ROLES" || extra+=("$r")
    done <<<"$have"
    [[ ${#extra[@]} -eq 0 ]] || warn "policy $label also grants: ${extra[*]} (left unchanged)"
    if [[ ${#missing[@]} -eq 0 ]]; then
        echo "Policy $label already granted"
        SUMMARY+=("reused: policy $label")
        return 0
    fi
    body="$(jq -cn --argjson attrs "$(attrs_json "$want")" '$ARGS.positional as $r
        | {type: "access", resources: [{attributes: $attrs}], roles: ($r | map({role_id: .}))}' \
        --args "${missing[@]}")"
    body_file="$WORK_DIR/policy-$step.json"
    printf '%s\n' "$body" >"$body_file"
    [[ "$DRY_RUN" == 1 ]] && printf '  policy body: %s\n' "$body"
    rw iam service-policy-create "$SID" --file "@$body_file" -f --api-version v1 --output JSON
    [[ "$DRY_RUN" == 1 ]] && return 0
    pid="$(jq -r '.id // empty' 2>/dev/null <<<"$RUN_OUT" || true)"
    [[ -n "$pid" ]] || record_unknown_and_die 2 "policy $label" "ibmcloud iam service-policies $SID"
    POLICIES_JSON="$(jq -c --argjson p "$body" --arg id "$pid" '. + [$p + {id: $id}]' <<<"$POLICIES_JSON")"
    record_created 2 "Delete policy $label ($pid)" ibmcloud iam service-policy-delete "$SID" "$pid" -f --api-version v1
    echo "Policy $label: $pid"
}

load_policies
want_is="$(jq -cn --arg rg "$RG_ID" '{serviceName: "is", resourceGroupId: $rg}')"
if [[ "$ADMIN_FALLBACK" == 1 ]]; then
    ALLOWED_ROLES="$(printf '%s\n' "$CRN_EDITOR" "$CRN_OPERATOR" "$CRN_IPSPOOF" "$CRN_ADMIN")"
    ensure_policy 4 "is roles in $RG_NAME" "$want_is" "$CRN_EDITOR" "$CRN_OPERATOR" "$CRN_IPSPOOF"
    ensure_policy 4a "is Administrator in $RG_NAME (admin fallback)" "$want_is" "$CRN_ADMIN"
else
    ALLOWED_ROLES="$(printf '%s\n' "$CRN_EDITOR" "$CRN_OPERATOR" "$CRN_IPSPOOF" "$ROLE_CRN")"
    ensure_policy 4 "is roles in $RG_NAME" "$want_is" "$CRN_EDITOR" "$CRN_OPERATOR" "$CRN_IPSPOOF" "$ROLE_CRN"
fi
ALLOWED_ROLES="$CRN_EDITOR"
ensure_policy 5 "transit Editor in $RG_NAME" \
    "$(jq -cn --arg rg "$RG_ID" '{serviceName: "transit", resourceGroupId: $rg}')" "$CRN_EDITOR"
ALLOWED_ROLES="$CRN_VIEWER"
ensure_policy 6 "Viewer on resource group $RG_NAME" \
    "$(jq -cn --arg rg "$RG_ID" '{resourceType: "resource-group", resource: $rg}')" "$CRN_VIEWER"

other="$(jq -r --argjson wants "$(printf '%s\n' "${EXPECTED_WANTS[@]}" | jq -cs .)" '
    .[]
    | ([.resources[]?.attributes[]? | {(.name): .value}] | add // {}) as $a
    | select(any($wants[]; . == ($a | del(.accountId))) | not)
    | "\(.id // "?"): \([.roles[]? | .display_name // .role_id] | join(", ")) on \($a | del(.accountId) | tostring)"' \
    <<<"$POLICIES_JSON")"
if [[ -n "$other" ]]; then
    warn "service ID $SID_NAME has other policies, beyond what MCD needs (left unchanged):"
    printf '  %s\n' "$other" >&2
fi

# ---------------------------------------------------------------------------
# Step 7: service-to-service authorization, load balancer -> VPC (account-wide).
# Reused only on an exact attribute match.
# ---------------------------------------------------------------------------
echo
echo "== Step 7: authorization is/load-balancer -> is/vpc (Editor)"
AUTHZ_ID=""
if ro iam authorization-policies; then
    mapfile -t authz_ids < <(ids_from_listing <<<"$RUN_OUT")
    for aid in "${authz_ids[@]+"${authz_ids[@]}"}"; do
        ro iam authorization-policy "$aid" --output JSON --api-version v1 || continue
        is_json object "$RUN_OUT" || continue
        if jq -e --arg acct "$ACCOUNT_ID" --arg editor "$CRN_EDITOR" '
            ([.subjects[]?.attributes[]? | {(.name): .value}] | add // {}) as $s
            | ([.resources[]?.attributes[]? | {(.name): .value}] | add // {}) as $t
            | $s == {accountId: $acct, serviceName: "is", resourceType: "load-balancer"}
              and $t == {accountId: $acct, serviceName: "is", resourceType: "vpc"}
              and ([.roles[]? | select(.role_id == $editor or .display_name == "Editor")] | length > 0)' \
            >/dev/null <<<"$RUN_OUT"; then
            AUTHZ_ID="$aid"
            break
        fi
    done
else
    warn "cannot list authorization policies; an 'already exists' error on create counts as reuse"
fi
if [[ -n "$AUTHZ_ID" ]]; then
    echo "Reusing authorization $AUTHZ_ID"
    SUMMARY+=("reused: authorization is/load-balancer -> is/vpc ($AUTHZ_ID)")
else
    authz_rc=0
    rw_try iam authorization-policy-create is is Editor \
        --source-resource-type load-balancer --target-resource-type vpc --output JSON || authz_rc=$?
    if [[ "$DRY_RUN" == 1 ]]; then
        :
    elif [[ "$authz_rc" == 0 ]]; then
        AUTHZ_ID="$(jq -r '.id // empty' 2>/dev/null <<<"$RUN_OUT" || true)"
        [[ -n "$AUTHZ_ID" ]] ||
            record_unknown_and_die 3 "authorization is/load-balancer -> is/vpc" "ibmcloud iam authorization-policies"
        record_created 3 "Delete authorization $AUTHZ_ID" \
            ibmcloud iam authorization-policy-delete "$AUTHZ_ID" -f
        echo "Authorization: $AUTHZ_ID"
    elif grep -qi "already exists" <<<"$RUN_OUT$RUN_ERR"; then
        echo "Authorization already exists; reusing it"
        SUMMARY+=("reused: authorization is/load-balancer -> is/vpc")
    else
        die "ibmcloud iam authorization-policy-create failed (exit $authz_rc)"
    fi
fi

# ---------------------------------------------------------------------------
# Step 9: API key, created last so a failed run leaves no key behind.
# ---------------------------------------------------------------------------
echo
echo "== Step 9: API key $KEY_NAME"
if [[ "$SID_NEW" != 1 || "$DRY_RUN" != 1 ]]; then
    if ro iam service-api-keys "$SID" -f; then
        key_count="$(grep -cE '(^|[[:space:]])ApiKey-' <<<"$RUN_OUT" || true)"
        if [[ "${key_count:-0}" -ge "$KEY_WARN_COUNT" ]]; then
            warn "$SID_NAME already has $key_count API keys; delete unused ones (ibmcloud iam service-api-keys $SID)"
        fi
    fi
fi

if [[ "$DRY_RUN" == 1 ]]; then
    rw iam service-api-key-create "$KEY_NAME" "$SID" -d "$DESC" --file "<temp-file>" -f
    [[ "$SELF_CHECK" == 1 ]] &&
        echo "[dry-run] would self-check: ibmcloud login --apikey @<temp-file>, then ibmcloud is vpcs --resource-group-id $RG_ID"
    echo
    echo "Dry run complete; nothing was changed."
    SUCCESS=1
    exit 0
fi

set +x
KEY_FILE="$(mktemp "$HOME/.ibm-mcd-key.XXXXXX")"
KEY_ATTEMPTED=1
RW_HIDE_STDOUT=1
rw iam service-api-key-create "$KEY_NAME" "$SID" -d "$DESC" --file "$KEY_FILE" -f
RW_HIDE_STDOUT=0
KEY_CREATED=1
record_created 1 "Delete API key $KEY_NAME" ibmcloud iam service-api-key-delete "$KEY_NAME" "$SID" -f
API_KEY="$(jq -r '.apikey // empty' "$KEY_FILE" 2>/dev/null || true)"
[[ -n "$API_KEY" ]] || die "API key file has no apikey field"

if [[ -n "$OUT_FILE" ]]; then
    OUT_CREATED=1
    printf '%s\n' "$API_KEY" >"$OUT_FILE"
    chmod 600 "$OUT_FILE"
    KEY_HANDED=1
fi

# ---------------------------------------------------------------------------
# Output: only reached when every step succeeded. From here on the key is the
# user's: an interruption no longer deletes it.
# ---------------------------------------------------------------------------
echo
echo "Summary:"
for s in "${SUMMARY[@]}"; do
    printf '  %s\n' "$s"
done
echo "Uninstaller (removes only what this run created): $UNINSTALLER"
echo
echo "----------------------------------------------------------------------------------------"
echo "Enter these values in Cisco Multicloud Defense when adding the IBM Cloud account"
echo "----------------------------------------------------------------------------------------"
printf 'IBM Account ID      : %s\n' "$ACCOUNT_ID"
printf 'Resource Group ID   : %s\n' "$RG_ID"
if [[ -n "$OUT_FILE" ]]; then
    printf 'API Key             : written to %s (mode 600)\n' "$OUT_FILE"
else
    printf 'API Key             : %s\n' "$API_KEY"
fi
echo "----------------------------------------------------------------------------------------"
echo "The API key cannot be retrieved again. Store it now; when rotating, delete the old key"
echo "from MCD and from IBM Cloud."
KEY_HANDED=1

# ---------------------------------------------------------------------------
# Step 10: optional self-check with the new key in a throwaway CLI home that
# shares the installed plugins. A failure is a warning only.
# ---------------------------------------------------------------------------
if [[ "$SELF_CHECK" == 1 ]]; then
    echo
    echo "== Step 10: self-check with the new key"
    check_home="$WORK_DIR/cli-home"
    plugins_src="${IBMCLOUD_HOME:-$HOME}/.bluemix/plugins"
    mkdir -p "$check_home/.bluemix"
    [[ -d "$plugins_src" ]] && ln -s "$plugins_src" "$check_home/.bluemix/plugins"
    login_args=(login --apikey "@$KEY_FILE" -r "${REGION:-us-south}")
    show_cmd "[read]" "${login_args[@]}"
    show_cmd "[read]" is vpcs --resource-group-id "$RG_ID"
    check_err="$WORK_DIR/selfcheck.err"
    ok=0
    deadline=$((SECONDS + SELF_CHECK_SECS))
    while :; do
        if IBMCLOUD_HOME="$check_home" ibmcloud "${login_args[@]}" </dev/null >/dev/null 2>"$check_err" &&
            IBMCLOUD_HOME="$check_home" ibmcloud is vpcs --resource-group-id "$RG_ID" \
                </dev/null >/dev/null 2>"$check_err"; then
            ok=1
            break
        fi
        grep -qi "not a registered command" "$check_err" && break
        [[ "$SECONDS" -lt "$deadline" ]] || break
        sleep "$SELF_CHECK_INTERVAL"
    done
    if [[ "$ok" == 1 ]]; then
        echo "Self-check passed: the new key lists VPCs in $RG_NAME"
    else
        warn "self-check did not pass; IAM may still be propagating. The key is valid and kept. Last error:"
        sed 's/^/  /' "$check_err" >&2 || true
    fi
    rm -rf -- "$check_home"
fi
SUCCESS=1
