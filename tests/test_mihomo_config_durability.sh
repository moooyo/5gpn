#!/usr/bin/env bash
# Exercise reset publication failures with real file copies and renames. The
# Core parser and ownership preflight are separate contracts; only those are
# stubbed here, while sync failures are injected at each publication boundary.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH_LIB_ONLY=1 source "$ROOT/install.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/5gpn-mihomo-config-durability.XXXXXX")"
TMP="$(readlink -f -- "$TMP")"
printf '%s\n' '5gpn-mihomo-config-durability-test-v1' > "$TMP/.5gpn-test-owned"
cleanup() {
    [[ -n "$TMP" && -d "$TMP" && ! -L "$TMP" \
       && "$(readlink -f -- "$TMP")" == "$TMP" \
       && "${TMP##*/}" == 5gpn-mihomo-config-durability.* \
       && "$(cat "$TMP/.5gpn-test-owned")" == 5gpn-mihomo-config-durability-test-v1 ]] \
        || return 1
    rm -rf -- "$TMP"
}
trap cleanup EXIT

BASE_DIR="$TMP/runtime"
MIHOMO_BIN="$TMP/fake-mihomo"
FIVEGPN_SERVICE_USER="$(id -un)"
FIVEGPN_SERVICE_GROUP="$(id -gn)"
BASE_DOMAIN=example.test
MIHOMO_LISTEN_IPS=192.0.2.10
mkdir -p "$BASE_DIR/etc/mihomo"
cp "$ROOT/etc/mihomo/config.yaml.tmpl" "$BASE_DIR/etc/mihomo/config.yaml.tmpl"
cat > "$MIHOMO_BIN" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" == -t && "$2" == -f && -s "$3" ]] || exit 1
printf 'validate\n' >> "$EVENTS"
MOCK
chmod 0755 "$MIHOMO_BIN"

fixed_owned_dir_is_safe() { :; }
runtime_directory_slot_is_safe() { :; }
runtime_file_slot_is_safe() { :; }
runtime_tree_has_only_plain_entries() { :; }
chown() { :; }
resolve_mihomo_listen_ips() { printf '%s\n' "$1"; }
mihomo_controller_inspection() { sha256sum "$1" | awk '{print $1}'; }
mihomo_controller_inspection_field() {
    case "$2" in
        secret) printf '%s\n' existing-secret ;;
        raw_revision) printf '%s\n' "$1" ;;
        *) return 1 ;;
    esac
}
check_root() { :; }
install_gum_for_managed_deployment() { :; }
load_mihomo_reset_context() { :; }
restart_services() { printf 'restart\n' >> "$EVENTS"; }
err() { printf 'error: %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*"; }
info() { printf 'info: %s\n' "$*"; }
ok() { printf 'ok: %s\n' "$*"; }

sync() {
    local stage
    [[ "$#" == 2 && "$1" == -f ]] || return 99
    case "$2" in
        "$MIHOMO_DIR"/.config.yaml.*) stage=candidate ;;
        "$CONFIG".bak.*) stage=backup ;;
        "$MIHOMO_DIR")
            if [[ -f "$CONFIG" ]] && ! cmp -s "$CONFIG" "$ORIGINAL"; then
                stage=published-directory
            else
                stage=backup-directory
            fi
            ;;
        *) return 99 ;;
    esac
    printf 'sync:%s\n' "$stage" >> "$EVENTS"
    [[ "$FAULT" != "$stage" && "$FAULT" != any ]] || return 73
    command sync "$@"
}
mv() {
    printf 'rename\n' >> "$EVENTS"
    [[ "$FAULT" != rename ]] || return 74
    command mv "$@"
}

prepare_case() {
    local name="$1" existing="$2"
    CONF_DIR="$TMP/$name"
    MIHOMO_DIR="$CONF_DIR/mihomo"
    CONFIG="$MIHOMO_DIR/config.yaml"
    ORIGINAL="$CONF_DIR/original.yaml"
    OUTPUT="$CONF_DIR/output"
    EVENTS="$CONF_DIR/events"
    export EVENTS
    mkdir -p "$MIHOMO_DIR"
    printf "secret: 'existing-secret'\n# operator-only entry\n" > "$ORIGINAL"
    if [[ "$existing" == yes ]]; then
        cp "$ORIGINAL" "$CONFIG"
    fi
    : > "$EVENTS"
    MIHOMO_CONFIG_COMMIT_STATE=stale
    MIHOMO_SEED_PORTS_REQUIRED=91
}

assert_no_candidate() {
    if compgen -G "$MIHOMO_DIR/.config.yaml.*" >/dev/null; then
        fail "$FAULT left an unpublished config candidate"
    fi
}
assert_backup() {
    local expected="$1" backup
    local -a backups=()
    while IFS= read -r backup; do backups+=("$backup"); done \
        < <(compgen -G "$CONFIG.bak.*" || true)
    [[ "${#backups[@]}" == "$expected" ]] \
        || fail "$FAULT retained ${#backups[@]} backups, expected $expected"
    if [[ "$expected" == 1 ]]; then
        cmp -s "${backups[0]}" "$ORIGINAL" \
            || fail "$FAULT changed or removed the original backup bytes"
        [[ "$(stat -c %a "${backups[0]}")" == 640 ]] \
            || fail "$FAULT did not protect the retained backup"
    fi
}
assert_no_success_or_restart() {
    if grep -q '^ok:' "$OUTPUT" || grep -qx restart "$EVENTS"; then
        fail "$FAULT reported success or restarted after failed publication"
    fi
}
assert_seed() {
    [[ -s "$CONFIG" ]] && ! cmp -s "$CONFIG" "$ORIGINAL" \
        || fail "$FAULT did not leave the published seed visible"
    grep -q '^mode: rule$' "$CONFIG" \
        || fail "$FAULT published a different seed"
    [[ "$MIHOMO_SEED_PORTS_REQUIRED" == 1 ]] \
        || fail "$FAULT lost seed readiness after publication"
}

for FAULT in candidate backup backup-directory rename published-directory; do
    prepare_case "reset-$FAULT" yes
    if reset_mihomo_config > "$OUTPUT" 2>&1; then
        fail "$FAULT was ignored during reset"
    fi
    assert_no_candidate
    assert_no_success_or_restart
    if [[ "$FAULT" == candidate ]]; then
        assert_backup 0
    else
        assert_backup 1
    fi
    if [[ "$FAULT" == published-directory ]]; then
        assert_seed
        [[ "$MIHOMO_CONFIG_COMMIT_STATE" == committed-undurable ]] \
            || fail "post-rename failure lost its committed-undurable state"
        grep -q 'became visible.*durability was not confirmed.*committed-undurable' "$OUTPUT" \
            || fail "post-rename failure did not explain the visible, uncertain commit"
    else
        cmp -s "$CONFIG" "$ORIGINAL" \
            || fail "$FAULT replaced the operator config before durable preparation"
        [[ "$MIHOMO_CONFIG_COMMIT_STATE" == not-committed \
           && "$MIHOMO_SEED_PORTS_REQUIRED" == 0 ]] \
            || fail "$FAULT incorrectly reported a committed seed"
    fi
    pass "reset rejects $FAULT failure, preserves recovery bytes, and does not restart"
done

FAULT=none
prepare_case reset-success yes
reset_mihomo_config > "$OUTPUT" 2>&1 || fail "durable reset failed"
assert_seed
assert_backup 1
assert_no_candidate
grep -q "^secret: 'existing-secret'$" "$CONFIG" \
    || fail "durable reset changed the inspected controller secret"
[[ "$MIHOMO_CONFIG_COMMIT_STATE" == committed ]] \
    || fail "durable reset did not expose its committed state"
[[ "$(paste -sd '|' "$EVENTS")" == 'validate|sync:candidate|sync:backup|sync:backup-directory|rename|sync:published-directory|restart' ]] \
    || fail "reset restarted before the candidate, backup, and directory were durable"
pass "durable reset retains the old bytes and restarts only after the final sync"

for FAULT in candidate published-directory none; do
    prepare_case "seed-$FAULT" no
    if render_mihomo_config > "$OUTPUT" 2>&1; then
        [[ "$FAULT" == none ]] || fail "fresh seed ignored $FAULT failure"
    else
        [[ "$FAULT" != none ]] || fail "durable fresh seed failed"
        assert_no_success_or_restart
    fi
    assert_no_candidate
    assert_backup 0
    if [[ "$FAULT" == candidate ]]; then
        [[ ! -e "$CONFIG" && "$MIHOMO_CONFIG_COMMIT_STATE" == not-committed \
           && "$MIHOMO_SEED_PORTS_REQUIRED" == 0 ]] \
            || fail "fresh seed became visible after candidate sync failure"
    else
        assert_seed
        if [[ "$FAULT" == none ]]; then
            [[ "$MIHOMO_CONFIG_COMMIT_STATE" == committed ]] \
                || fail "durable fresh seed did not expose its committed state"
        else
            [[ "$MIHOMO_CONFIG_COMMIT_STATE" == committed-undurable ]] \
                || fail "fresh seed lost its uncertain post-rename state"
        fi
    fi
    pass "fresh seed handles $FAULT without inventing a backup or rolling back"
done

FAULT=any
prepare_case preserve-existing yes
render_mihomo_config > "$OUTPUT" 2>&1 || fail "preserving an existing config performed publication"
cmp -s "$CONFIG" "$ORIGINAL" || fail "normal reinstall changed the operator file"
[[ "$(cat "$EVENTS")" == validate && "$MIHOMO_CONFIG_COMMIT_STATE" == not-committed \
   && "$MIHOMO_SEED_PORTS_REQUIRED" == 0 ]] \
    || fail "normal reinstall inherited an old commit state or published a seed"
assert_backup 0
assert_no_candidate
pass "normal reinstall preserves the operator file without running publication syncs"

printf 'mihomo config durability: PASS\n'
