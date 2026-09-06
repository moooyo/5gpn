#!/usr/bin/env bash
# Exercise interrupted certificate candidates through real filesystem recovery.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/5gpn-cert-candidate-recovery.XXXXXX")"
printf '5gpn-cert-candidate-recovery-test\n' > "$TMP/.5gpn-test-owned"
cleanup() {
    [[ -n "$TMP" && "$(realpath -e -- "$TMP")" == "$TMP" \
       && -f "$TMP/.5gpn-test-owned" && ! -L "$TMP/.5gpn-test-owned" ]] || return 1
    case "$TMP" in /tmp/5gpn-*|/var/tmp/5gpn-*) ;; *) return 1 ;; esac
    printf '5gpn-cert-candidate-recovery-test\n' | cmp -s - "$TMP/.5gpn-test-owned" || return 1
    rm -rf -- "$TMP"
}
trap cleanup EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

# shellcheck source=../scripts/publication-fs.sh
source "$ROOT/scripts/publication-fs.sh"
# shellcheck source=../scripts/cert-role-ctl.sh
source "$ROOT/scripts/cert-role-ctl.sh"

accept_pair() { [[ -s "$1" && -s "$2" && ( "$3" == dot || "$3" == console ) ]]; }
cert_role_ctl_group_gid_override() { printf '%s\n' "$CASE_ROLE_GID"; }

tree_fingerprint() {
    find "$CERT_ROOT" -xdev -printf '%P|%y|%m|%U|%G|%i|%n|%l\n' | LC_ALL=C sort
    find "$CERT_ROOT" -xdev -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
}

assert_current_unchanged() {
    local role
    for role in dot console; do
        [[ "$(readlink -- "$CERT_ROOT/$role/current")" == "${CURRENT_BEFORE[$role]}" ]] \
            || fail "$CASE_LABEL recovery changed $role current"
        cmp -s "$SOURCE_A/fullchain.pem" "$CERT_ROOT/$role/current/fullchain.pem" \
            && cmp -s "$SOURCE_A/privkey.pem" "$CERT_ROOT/$role/current/privkey.pem" \
            || fail "$CASE_LABEL recovery changed committed $role certificate bytes"
    done
}

recover_candidate() {
    local candidate="$1" before
    before="$(tree_fingerprint)"
    cert_role_ctl_tree_is_recoverable \
        || fail "$CASE_LABEL $CUT_POINT residue failed read-only preflight"
    [[ "$(tree_fingerprint)" == "$before" ]] \
        || fail "$CASE_LABEL $CUT_POINT preflight mutated the tree"
    cert_role_ctl_repair_recoverable_tree \
        || fail "$CASE_LABEL $CUT_POINT residue could not repair forward"
    [[ ! -e "$candidate" && ! -L "$candidate" ]] \
        || fail "$CASE_LABEL $CUT_POINT candidate survived recovery"
    assert_current_unchanged
    cert_role_ctl_validate_current \
        || fail "$CASE_LABEL $CUT_POINT recovery did not restore strict current state"
}

run_identity_case() (
    CASE_LABEL="$1"
    CASE_ROLE_GID="$2"
    local_root="$TMP/$CASE_LABEL"
    CERT_ROOT="$local_root/config/cert"
    SOURCE_A="$local_root/source-a"
    SOURCE_B="$local_root/source-b"
    CERT_ROLE_CTL_ROOT="$CERT_ROOT"
    CERT_ROLE_CTL_ALLOW_TEST_ROOT=1
    CERT_ROLE_CTL_ALLOW_CREATE=1
    CERT_ROLE_CTL_SERVICE_GROUP=candidate-test
    CERT_ROLE_CTL_SERVICE_GID="$CASE_ROLE_GID"
    CERT_ROLE_CTL_STAGE_PARENT="$local_root/run"
    mkdir -p "$CERT_ROOT" "$CERT_ROLE_CTL_STAGE_PARENT" "$SOURCE_A" "$SOURCE_B"
    chmod 0755 "$local_root/config"
    chmod 0751 "$CERT_ROOT"
    chmod 0700 "$CERT_ROLE_CTL_STAGE_PARENT"
    printf '5gpn-config\n' > "$local_root/config/.5gpn-owned"
    printf '5gpn-cert-root-v1\n' > "$CERT_ROOT/.5gpn-cert-root-owned"
    chmod 0644 "$local_root/config/.5gpn-owned" "$CERT_ROOT/.5gpn-cert-root-owned"
    printf 'committed-certificate\n' > "$SOURCE_A/fullchain.pem"
    printf 'committed-key\n' > "$SOURCE_A/privkey.pem"
    printf 'replacement-certificate\n' > "$SOURCE_B/fullchain.pem"
    printf 'replacement-key\n' > "$SOURCE_B/privkey.pem"
    chmod 0600 "$SOURCE_A"/* "$SOURCE_B"/*
    cert_role_ctl_publish_pair "$SOURCE_A/fullchain.pem" "$SOURCE_A/privkey.pem" accept_pair \
        || fail "$CASE_LABEL could not create committed roles: $CERT_ROLE_CTL_LAST_ERROR"
    declare -A CURRENT_BEFORE=()
    for role in dot console; do
        CURRENT_BEFORE[$role]="$(readlink -- "$CERT_ROOT/$role/current")"
    done

    # mktemp precedes the ownership claim, so the empty 0700 root-group state
    # must remain recoverable even when the service has a different GID.
    CUT_POINT=preclaim
    candidate="$(mktemp -d "$CERT_ROOT/dot/generations/.new.XXXXXX")"
    recover_candidate "$candidate"

    # Kill the actual publisher after each staging mutation. No cleanup trap
    # can run, and the next invocation must handle the resulting real tree.
    for CUT_POINT in claimed directory certificate key; do
        (
            chown() {
                command chown "$@" || return
                if [[ "$CUT_POINT" == claimed \
                   && "${!#}" == "$CERT_ROOT/dot/generations/.new."* ]]; then
                    kill -KILL "$BASHPID"
                fi
            }
            chmod() {
                command chmod "$@" || return
                if [[ "$CUT_POINT" == directory \
                   && "${!#}" == "$CERT_ROOT/dot/generations/.new."* ]]; then
                    kill -KILL "$BASHPID"
                fi
            }
            install() {
                command install "$@" || return
                case "$CUT_POINT:${!#}" in
                    "certificate:$CERT_ROOT/dot/generations/.new."*/fullchain.pem|\
                    "key:$CERT_ROOT/dot/generations/.new."*/privkey.pem)
                        kill -KILL "$BASHPID" ;;
                esac
            }
            cert_role_ctl_publish_pair "$SOURCE_B/fullchain.pem" "$SOURCE_B/privkey.pem" accept_pair
        ) > "$local_root/interrupted-$CUT_POINT.log" 2>&1 &
        publisher_pid=$!
        publisher_status=0
        wait "$publisher_pid" 2>/dev/null || publisher_status=$?
        [[ "$publisher_status" == 137 ]] \
            || fail "$CASE_LABEL $CUT_POINT publisher did not reach the SIGKILL boundary (status=$publisher_status)"
        candidates=()
        publication_fs_find_entries candidates "$CERT_ROOT/dot/generations" \
            -mindepth 1 -maxdepth 1 -name '.new.*' \
            || fail "$CASE_LABEL could not enumerate the interrupted candidate"
        [[ "${#candidates[@]}" == 1 ]] \
            || fail "$CASE_LABEL $CUT_POINT did not leave exactly one candidate"
        candidate="${candidates[0]}"
        [[ "$(stat -c %g -- "$candidate")" == "$CASE_ROLE_GID" ]] \
            || fail "$CASE_LABEL $CUT_POINT did not reach role ownership"
        expected_mode=750
        expected_count=0
        case "$CUT_POINT" in
            claimed) expected_mode=700 ;;
            certificate) expected_count=1 ;;
            key) expected_count=2 ;;
        esac
        [[ "$(stat -c %a -- "$candidate")" == "$expected_mode" ]] \
            || fail "$CASE_LABEL $CUT_POINT left unexpected directory mode"
        candidate_entries=()
        publication_fs_find_entries candidate_entries "$candidate" -mindepth 1 -maxdepth 1
        [[ "${#candidate_entries[@]}" == "$expected_count" ]] \
            || fail "$CASE_LABEL $CUT_POINT left unexpected file count"
        recover_candidate "$candidate"
    done
    pass "$CASE_LABEL interrupted publisher candidates repair without changing current"

    # The broader same-GID state must not admit untrusted metadata or names.
    unsafe_cases=(directory-mode file-mode symlink hardlink unexpected-file nested-directory fifo)
    if [[ "${EUID:-$(id -u)}" == 0 ]]; then
        unsafe_cases+=(directory-owner file-owner directory-group file-group)
        [[ "$CASE_ROLE_GID" == "$(id -g)" ]] \
            || unsafe_cases+=(unclaimed-directory unclaimed-file)
    fi
    for unsafe_case in "${unsafe_cases[@]}"; do
        candidate="$CERT_ROOT/dot/generations/.new.UNSAFE"
        mkdir "$candidate"
        chown "$(id -u):$CASE_ROLE_GID" "$candidate"
        chmod 0750 "$candidate"
        install -o "$(id -u)" -g "$CASE_ROLE_GID" -m 0640 \
            "$SOURCE_B/fullchain.pem" "$candidate/fullchain.pem"
        case "$unsafe_case" in
            directory-mode) chmod 0770 "$candidate" ;;
            file-mode) chmod 0660 "$candidate/fullchain.pem" ;;
            symlink)
                rm -- "$candidate/fullchain.pem"
                ln -s "$SOURCE_B/fullchain.pem" "$candidate/fullchain.pem" ;;
            hardlink) ln "$candidate/fullchain.pem" "$local_root/external-link" ;;
            unexpected-file) mv "$candidate/fullchain.pem" "$candidate/unexpected.pem" ;;
            nested-directory) mkdir "$candidate/nested" ;;
            fifo) mkfifo "$candidate/privkey.pem" ;;
            directory-owner) chown 42421 "$candidate" ;;
            file-owner) chown 42421 "$candidate/fullchain.pem" ;;
            directory-group) chgrp 42421 "$candidate" ;;
            file-group) chgrp 42421 "$candidate/fullchain.pem" ;;
            unclaimed-directory)
                rm -- "$candidate/fullchain.pem"
                chgrp "$(id -g)" "$candidate" ;;
            unclaimed-file)
                chgrp "$(id -g)" "$candidate"
                chmod 0700 "$candidate" ;;
        esac
        unsafe_before="$(tree_fingerprint)"
        if cert_role_ctl_tree_is_recoverable; then
            fail "$CASE_LABEL $unsafe_case passed read-only preflight"
        fi
        if cert_role_ctl_repair_recoverable_tree; then
            fail "$CASE_LABEL $unsafe_case reached forward repair"
        fi
        [[ "$(tree_fingerprint)" == "$unsafe_before" ]] \
            || fail "$CASE_LABEL $unsafe_case rejection changed the unsafe tree"
        assert_current_unchanged
        case "$unsafe_case" in
            unexpected-file) rm -- "$candidate/unexpected.pem" ;;
            unclaimed-directory) ;;
            *) rm -- "$candidate/fullchain.pem" ;;
        esac
        [[ "$unsafe_case" != hardlink ]] || rm -- "$local_root/external-link"
        [[ "$unsafe_case" != nested-directory ]] || rmdir -- "$candidate/nested"
        [[ "$unsafe_case" != fifo ]] || rm -- "$candidate/privkey.pem"
        rmdir -- "$candidate"
    done
    cert_role_ctl_validate_current || fail "$CASE_LABEL negative cases damaged committed roles"
    pass "$CASE_LABEL unsafe candidate metadata is refused before any repair mutation"
)

run_identity_case same-gid "$(id -g)"
if [[ "${EUID:-$(id -u)}" == 0 ]]; then
    run_identity_case distinct-host-gid 42420
else
    pass "distinct host GID and foreign-owner cases require root"
fi
