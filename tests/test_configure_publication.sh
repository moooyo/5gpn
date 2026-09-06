#!/usr/bin/env bash
# Exercise persistent configure intent, replay, and boot gating against real
# private files. Core validation and systemd observations are mocked explicitly;
# this suite never starts, stops, or modifies a product service.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH_LIB_ONLY=1 source "$ROOT/install.sh"
source "$ROOT/scripts/ui-generation.sh"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }
if [[ "$EUID" != 0 ]]; then
    printf 'SKIP: configure publication requires root for real ownership metadata\n'
    exit 0
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/5gpn-configure-publication.XXXXXX")"
TMP="$(readlink -f -- "$TMP")"
printf '%s\n' 5gpn-configure-publication-test-v1 > "$TMP/.5gpn-test-owned"
HELPER_PID=""
cleanup() {
    if [[ -n "$HELPER_PID" ]]; then
        kill -KILL "$HELPER_PID" 2>/dev/null || true
        wait "$HELPER_PID" 2>/dev/null || true
    fi
    [[ -n "$TMP" && -d "$TMP" && ! -L "$TMP" \
       && "$(readlink -f -- "$TMP")" == "$TMP" \
       && "${TMP##*/}" == 5gpn-configure-publication.* \
       && "$(cat "$TMP/.5gpn-test-owned")" == 5gpn-configure-publication-test-v1 ]] \
        || return 1
    rm -rf -- "$TMP"
}
trap cleanup EXIT

# Keep real coordinate validation, replacing only interface discovery.
local_ipv4_present() { [[ "$1" == 192.0.2.10 || "$1" == 192.0.2.11 ]]; }
configure_assert_runtime_gate_quiescent() { return 0; }
configure_assert_operator_config_revision() {
    [[ "$(sha256sum "$MIHOMO_DIR/config.yaml" | awk '{print $1}')" == "$ORIGINAL_YAML_REVISION" ]]
}
err() { printf 'error: %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*"; }
info() { printf 'info: %s\n' "$*"; }
ok() { printf 'ok: %s\n' "$*"; }

write_fixture_environment() {
    local gateway="$1"
    cat > "$CONF_DIR/dns.env" <<EOF
DNS_BASE_DOMAIN=example.test
DNS_PUBLIC_IP=203.0.113.10
DNS_GATEWAY_IP=$gateway
DNS_MIHOMO_LISTEN_IPS=192.0.2.10
CERT_MODE=cloudflare
CERT_EMAIL=operator@example.test
EOF
    chmod 0600 "$CONF_DIR/dns.env"
}
write_fixture_dns() {
    jq -n --arg gateway "$1" '{gateway:$gateway,policy:{operator_rule:"preserved"}}' \
        > "$FIVEGPN_STATE_DIR/dns.json"
    chmod 0600 "$FIVEGPN_STATE_DIR/dns.json"
}
fixture() {
    local name="$1"
    CONF_DIR="$TMP/$name"
    MIHOMO_DIR="$CONF_DIR/mihomo"
    FIVEGPN_STATE_DIR="$MIHOMO_DIR/5gpn"
    UI_DIR="$CONF_DIR/ui"
    DOT_CERT_DIR="$CONF_DIR/cert/dot"
    CONSOLE_CERT_DIR="$CONF_DIR/cert/console"
    mkdir -p "$FIVEGPN_STATE_DIR" "$UI_DIR"
    chmod 0755 "$CONF_DIR"
    printf '%s\n' "$CONF_OWNERSHIP_VALUE" > "$CONF_DIR/$CONF_OWNERSHIP_MARKER"
    chmod 0644 "$CONF_DIR/$CONF_OWNERSHIP_MARKER"
    printf "secret: 'controller-secret-must-not-be-persisted-in-intent'\n" > "$MIHOMO_DIR/config.yaml"
    chmod 0640 "$MIHOMO_DIR/config.yaml"
    ORIGINAL_YAML_REVISION="$(sha256sum "$MIHOMO_DIR/config.yaml" | awk '{print $1}')"
    write_fixture_environment 192.0.2.20
    write_fixture_dns 192.0.2.20
    load_persisted_install_config || fail "$name could not load fixture coordinates"
    GATEWAY_IP=192.0.2.21
    CONFIGURE_EXPECTED_OLD_GATEWAY=192.0.2.20
    CONFIGURE_CERT_CHANGED=0
    CONFIGURE_PROFILE_CHANGED=1
    CONFIGURE_DNS_GATE_REQUIRED=0
    CONFIGURE_RESTART_REQUIRED=1
    CONFIGURE_DNS_ENV_CHANGED=1
    CONFIGURE_GATEWAY_CHANGED=1
    CONFIGURE_PERSISTENT_TRANSACTION=1
    CONFIGURE_PENDING_REPAIR=0
    CONFIGURE_PUBLICATION_COMPLETE=0
    CONFIGURE_PENDING_DIGEST=""
    CONFIGURE_PENDING=()
    CONFIGURE_NODE_LOCK_HELD=1
    INSTALL_CERT_LOCK_HELD=1
    CONFIGURE_DNS_GATEWAY_COMMIT_STATE=not-committed
    DNS_ENV_PUBLICATION_COMMIT_STATE=not-committed
    CERT_ROLE_CTL_COMMIT_STATE=""
    CERT_PROVENANCE_COMMIT_STATE=not-committed
    CONFIGURE_CERT_PUBLICATION_COMPLETED=0
    PENDING_CF_TOKEN=cloudflare-secret-must-not-be-persisted-in-intent
    PENDING="$CONF_DIR/.configure-publication"
    CONFIGURE_RUNTIME_GATE_RECORD="$CONF_DIR/missing-run/configure-runtime-gate"
    CONFIGURE_RUNTIME_GATE_JOB="$CONF_DIR/missing-run/configure-runtime-gate.job"
    CONFIGURE_RUNTIME_GATE_ACK="$CONF_DIR/missing-run/configure-runtime-gate.ack"
    CONFIGURE_RUNTIME_GATE_RELEASE="$CONF_DIR/missing-run/configure-runtime-gate.release"
    INSTALL_LOCK_FILE="$CONF_DIR/missing-run/install.lock"
}
publish_fixture() {
    fixture "$1"
    configure_pending_publish || fail "$1 could not publish a valid intent"
}
assert_pending_absent() {
    configure_pending_state_is_absent || fail "$1 left persistent intent or staging"
}

publish_fixture valid
[[ "$(stat -Lc '%u:%g:%a:%h' "$PENDING")" == 0:0:600:1 ]] \
    || fail "published intent has unsafe ownership, mode, or link count"
[[ "$(wc -l < "$PENDING")" == 15 && "${#CONFIGURE_PENDING[@]}" == 15 ]] \
    || fail "published intent does not have exactly fifteen fields"
if grep -Eiq 'secret|token|password' "$PENDING"; then
    fail "persistent intent contains a credential or credential field"
fi
[[ "${CONFIGURE_PENDING[source_env_sha256]}" == "$LOADED_DNS_ENV_SOURCE_REVISION" \
   && "${CONFIGURE_PENDING[operator_yaml_sha256]}" == "$ORIGINAL_YAML_REVISION" \
   && "${CONFIGURE_PENDING[DNS_GATEWAY_IP]}" == 192.0.2.21 ]] \
    || fail "intent is not bound to the source files and confirmed target"
configure_pending_load || fail "strict loader rejected the published record"
pass "real publication is private, credential-free, and bound to fifteen current fields"

for fault in mode owner group hardlink symlink directory fifo oversized marker root-mode root-owner; do
    publish_fixture "unsafe-$fault"
    case "$fault" in
        mode) chmod 0640 "$PENDING" ;;
        owner) chown 10001:0 "$PENDING" ;;
        group) chown 0:10001 "$PENDING" ;;
        hardlink) ln "$PENDING" "$TMP/intent-hardlink" ;;
        symlink) mv "$PENDING" "$TMP/intent-target"; ln -s "$TMP/intent-target" "$PENDING" ;;
        directory) rm "$PENDING"; mkdir "$PENDING" ;;
        fifo) rm "$PENDING"; mkfifo "$PENDING" ;;
        oversized) printf '%5000s' x > "$PENDING" ;;
        marker) printf 'retired-owner\n' > "$CONF_DIR/$CONF_OWNERSHIP_MARKER" ;;
        root-mode) chmod 0777 "$CONF_DIR" ;;
        root-owner) chown 10001:0 "$CONF_DIR" ;;
    esac
    if configure_pending_load >/dev/null 2>&1; then fail "loader accepted $fault"; fi
    [[ -e "$PENDING" || -L "$PENDING" ]] || fail "loader removed unsafe $fault intent"
done
pass "loader refuses unsafe roots, ownership, modes, links, special files, and oversized intent"

for fault in extra missing duplicate version hash boolean gateway domain listen mode email crlf; do
    publish_fixture "invalid-$fault"
    case "$fault" in
        extra) printf 'extra=value\n' >> "$PENDING" ;;
        missing) sed -i '$d' "$PENDING" ;;
        duplicate) sed -i '2s/^source_env_sha256=/version=/' "$PENDING" ;;
        version) sed -i 's/^version=.*/version=2/' "$PENDING" ;;
        hash) sed -i 's/^source_dns_sha256=.*/source_dns_sha256=invalid/' "$PENDING" ;;
        boolean) sed -i 's/^profile_changed=.*/profile_changed=2/' "$PENDING" ;;
        gateway) sed -i 's/^source_gateway=.*/source_gateway=999.0.2.20/' "$PENDING" ;;
        domain) sed -i 's/^DNS_BASE_DOMAIN=.*/DNS_BASE_DOMAIN=invalid_domain/' "$PENDING" ;;
        listen) sed -i 's/^DNS_MIHOMO_LISTEN_IPS=.*/DNS_MIHOMO_LISTEN_IPS=127.0.0.1/' "$PENDING" ;;
        mode) sed -i 's/^CERT_MODE=.*/CERT_MODE=legacy/' "$PENDING" ;;
        email) sed -i 's/^CERT_EMAIL=.*/CERT_EMAIL=invalid/' "$PENDING" ;;
        crlf) sed -i 's/$/\r/' "$PENDING" ;;
    esac
    before="$(sha256sum "$PENDING")"
    if configure_pending_load >/dev/null 2>&1; then fail "loader accepted invalid $fault"; fi
    [[ "$(sha256sum "$PENDING")" == "$before" ]] || fail "loader rewrote invalid $fault"
done
pass "strict decode rejects unknown, missing, duplicate, invalid, and retired values unchanged"

publish_fixture drift
printf '\n' >> "$PENDING"
if configure_pending_assert_current >/dev/null 2>&1; then fail "intent drift retained authorization"; fi
if configure_pending_clear >/dev/null 2>&1; then fail "changed intent was cleared"; fi
[[ -f "$PENDING" ]] || fail "changed intent was removed"
pass "a changed intent cannot authorize publication or clearing"

for fault in candidate directory; do
    (
        fixture "sync-$fault"
        sync() {
            if [[ "$fault" == candidate && "$2" == "$CONF_DIR"/.configure-publication.* ]] \
               || [[ "$fault" == directory && "$2" == "$CONF_DIR" ]]; then return 73; fi
            command sync "$@"
        }
        if configure_pending_publish >/dev/null 2>&1; then fail "intent ignored $fault sync failure"; fi
        [[ "$(sha256sum "$CONF_DIR/dns.env" | awk '{print $1}')" == "$LOADED_DNS_ENV_SOURCE_REVISION" ]] \
            || fail "intent failure changed dns.env"
        jq -e '.gateway == "192.0.2.20"' "$FIVEGPN_STATE_DIR/dns.json" >/dev/null \
            || fail "intent failure changed the DNS gateway"
        if [[ "$fault" == candidate ]]; then
            assert_pending_absent "candidate sync failure"
        else
            [[ -f "$PENDING" ]] || fail "visible intent disappeared after directory sync failure"
            configure_pending_load || fail "visible intent cannot be reloaded for forward recovery"
        fi
    )
done
pass "intent sync failures precede runtime-input publication and retain only visible recovery state"

for retry_fault in retained-file directory; do
    (
        fixture "retry-durability-$retry_fault"
        # Use the real listener-only transaction, whose sole target write is
        # dns.env. Its systemd/Core observations are fixtures, while both the
        # persistent intent and the environment publisher remain production.
        GATEWAY_IP=192.0.2.20
        MIHOMO_LISTEN_IPS=192.0.2.11
        CONFIGURE_GATEWAY_CHANGED=0
        CONFIGURE_PROFILE_CHANGED=0
        original_env="$(sha256sum "$CONF_DIR/dns.env")"
        original_dns="$(sha256sum "$FIVEGPN_STATE_DIR/dns.json")"
        original_yaml="$(sha256sum "$MIHOMO_DIR/config.yaml")"
        EVENTS="$TMP/retry-$retry_fault.events"
        : > "$EVENTS"
        acquire_install_cert_lock() { INSTALL_CERT_LOCK_HELD=1; }
        release_install_cert_lock() { INSTALL_CERT_LOCK_HELD=0; }
        configure_revalidate_selected_operator_config() { configure_assert_operator_config_revision; }
        configure_assert_runtime_state_before_publication() { :; }
        validate_existing_runtime_documents() {
            VALIDATED_DNS_SOURCE_REVISION="$(sha256sum "$FIVEGPN_STATE_DIR/dns.json" | awk '{print $1}')"
        }
        configure_quiesce_runtime_for_gateway() {
            CONFIGURE_RUNTIME_FENCE_ATTEMPTED=1
            CONFIGURE_RUNTIME_FENCED_BY_US=1
            CONFIGURE_RUNTIME_QUIESCED_BY_US=0
        }
        configure_force_runtime_inactive_for_gate() { :; }
        configure_read_mihomo_runtime_state() { CONFIGURE_MIHOMO_ACTIVE_STATE=inactive; }
        configure_release_runtime_start_fence() {
            [[ ! -e "$PENDING" ]] || fail "retry released runtime before clearing the completed intent"
        }
        configure_validate_runtime_before_start() {
            configure_assert_operator_config_revision \
                && jq -e --arg gateway "$GATEWAY_IP" '.gateway == $gateway' "$FIVEGPN_STATE_DIR/dns.json" >/dev/null
        }
        eval "$(sed -n '/^write_dns_env()/,/^}/p' "$ROOT/install.sh" \
            | sed '1s/^write_dns_env()/production_write_dns_env()/')"
        write_dns_env() {
            printf 'target-write\n' >> "$EVENTS"
            production_write_dns_env "$@"
        }
        sync() {
            local stage
            case "$2" in
                "$PENDING") stage=retained-file ;;
                "$CONF_DIR") stage=directory ;;
                "$CONF_DIR"/.configure-publication.*) stage=intent-candidate ;;
                *) stage=target-file ;;
            esac
            printf 'sync:%s\n' "$stage" >> "$EVENTS"
            [[ "$stage" != "$FAIL_SYNC_STAGE" ]] || return 73
            command sync "$@"
        }
        assert_original_inputs() {
            [[ "$(sha256sum "$CONF_DIR/dns.env")" == "$original_env" \
               && "$(sha256sum "$FIVEGPN_STATE_DIR/dns.json")" == "$original_dns" \
               && "$(sha256sum "$MIHOMO_DIR/config.yaml")" == "$original_yaml" \
               && -z "$(find "$UI_DIR" -mindepth 1 -print -quit)" ]] \
                || fail "$retry_fault retry wrote target inputs before durable authorization"
            if grep -qx target-write "$EVENTS"; then
                fail "$retry_fault retry invoked a target publisher before durable authorization"
            fi
        }

        FAIL_SYNC_STAGE=directory
        if configure_apply_environment_transaction 192.0.2.20 >/dev/null 2>&1; then
            fail "initial transaction ignored its post-rename intent directory sync failure"
        fi
        [[ -f "$PENDING" ]] || fail "post-rename failure did not retain visible intent"
        assert_original_inputs
        retained_identity="$(stat -Lc '%d:%i' "$PENDING")"
        configure_pending_load || fail "retained intent could not be reloaded after failed directory sync"
        retained_digest="$CONFIGURE_PENDING_DIGEST"
        CONFIGURE_PENDING_REPAIR=1

        : > "$EVENTS"
        FAIL_SYNC_STAGE="$retry_fault"
        if configure_apply_environment_transaction 192.0.2.20 >/dev/null 2>&1; then
            fail "retry reused visible intent despite $retry_fault sync failure"
        fi
        assert_original_inputs
        [[ "$(stat -Lc '%d:%i' "$PENDING")" == "$retained_identity" \
           && "$(sha256sum "$PENDING" | awk '{print $1}')" == "$retained_digest" ]] \
            || fail "failed retry replaced or rewrote the retained intent"
        grep -qx sync:retained-file "$EVENTS" || fail "retry did not resync the retained intent file"
        if [[ "$retry_fault" == directory ]]; then
            grep -qx sync:directory "$EVENTS" || fail "retry did not resync the retained intent directory"
        fi

        : > "$EVENTS"
        FAIL_SYNC_STAGE=none
        configure_apply_environment_transaction 192.0.2.20 > "$TMP/retry-success-output" 2>&1 \
            || { cat "$TMP/retry-success-output" >&2; fail "transaction could not continue after retained intent durability recovered"; }
        [[ "$(head -3 "$EVENTS" | paste -sd '|')" == 'sync:retained-file|sync:directory|target-write' ]] \
            || fail "retry target publication did not follow both retained intent syncs"
        [[ "$(dns_env_value_from_file "$CONF_DIR/dns.env" DNS_MIHOMO_LISTEN_IPS)" == 192.0.2.11 \
           && "$(sha256sum "$FIVEGPN_STATE_DIR/dns.json")" == "$original_dns" \
           && "$(sha256sum "$MIHOMO_DIR/config.yaml")" == "$original_yaml" \
           && -z "$(find "$UI_DIR" -mindepth 1 -print -quit)" ]] \
            || fail "successful listener retry changed unrelated runtime inputs"
        assert_pending_absent "completed durable retry"
    )
done
pass "retained visible intent must resync its file and directory before any retry target write"

for fault in lock gate yaml env; do
    (
        fixture "preflight-$fault"
        case "$fault" in
            lock) INSTALL_CERT_LOCK_HELD=0 ;;
            gate) configure_assert_runtime_gate_quiescent() { return 1; } ;;
            yaml) printf '# concurrent edit\n' >> "$MIHOMO_DIR/config.yaml" ;;
            env) printf '# concurrent edit\n' >> "$CONF_DIR/dns.env" ;;
        esac
        if configure_pending_publish >/dev/null 2>&1; then fail "intent bypassed $fault precondition"; fi
        assert_pending_absent "$fault precondition"
    )
done
pass "intent publication requires held locks, quiescence, and unchanged input revisions"

for fault in safe symlink hardlink mode owner directory; do
    fixture "staging-$fault"
    staged="$CONF_DIR/.configure-publication.candidate"
    printf 'partial-intent\n' > "$staged"
    chmod 0600 "$staged"
    case "$fault" in
        symlink) rm "$staged"; ln -s "$CONF_DIR/dns.env" "$staged" ;;
        hardlink) ln "$staged" "$TMP/staging-hardlink-peer" ;;
        mode) chmod 0644 "$staged" ;;
        owner) chown 10001:0 "$staged" ;;
        directory) rm "$staged"; mkdir "$staged" ;;
    esac
    if configure_pending_state_is_absent; then fail "$fault staging did not block startup"; fi
    if configure_pending_publish >/dev/null 2>&1; then fail "$fault staging authorized replay"; fi
    if [[ "$fault" == safe ]]; then
        configure_pending_remove_staging || fail "safe staging could not be removed"
        assert_pending_absent "safe staging cleanup"
    else
        if configure_pending_remove_staging >/dev/null 2>&1; then fail "unsafe $fault staging was removed"; fi
        [[ -e "$staged" || -L "$staged" ]] || fail "unsafe $fault staging changed"
    fi
done
pass "staging never authorizes replay and only safe private residue may be removed"

for env_state in source target; do
    for dns_state in source target; do
        publish_fixture "replay-$env_state-$dns_state"
        [[ "$env_state" == source ]] || write_fixture_environment 192.0.2.21
        [[ "$dns_state" == source ]] || write_fixture_dns 192.0.2.21
        configure_pending_validate_recovery_inputs || fail "replay rejected $env_state/$dns_state"
        configure_pending_adopt_target >/dev/null || fail "replay could not adopt target"
        [[ "$GATEWAY_IP" == 192.0.2.21 && "$CONFIGURE_PROFILE_CHANGED" == 1 \
           && "$CONFIGURE_DNS_ENV_CHANGED" == 1 && "$CONFIGURE_ANY_CHANGE" == 1 ]] \
            || fail "already-written coordinates erased the outstanding profile effect"
        if [[ "$dns_state" == target ]]; then
            [[ "$CONFIGURE_GATEWAY_CHANGED" == 0 ]] || fail "target gateway was scheduled for replacement again"
        else
            [[ "$CONFIGURE_GATEWAY_CHANGED" == 1 ]] || fail "source gateway lost its required publication"
        fi
    done
done
for fault in env gateway yaml; do
    publish_fixture "third-$fault"
    case "$fault" in
        env) write_fixture_environment 192.0.2.22 ;;
        gateway) write_fixture_dns 192.0.2.22 ;;
        yaml) printf '# third-party edit\n' >> "$MIHOMO_DIR/config.yaml" ;;
    esac
    if configure_pending_validate_recovery_inputs >/dev/null 2>&1; then fail "replay adopted a third $fault state"; fi
    [[ -f "$PENDING" ]] || fail "replay discarded intent after third $fault state"
done
pass "replay accepts only original/target inputs and preserves effects after partial publication"

(
    publish_fixture finish
    configure_validate_runtime_before_start() {
        jq -e --arg gateway "$GATEWAY_IP" '.gateway == $gateway' "$FIVEGPN_STATE_DIR/dns.json" >/dev/null
    }
    CONFIGURE_PENDING_REPAIR=1
    if configure_pending_finish_before_activation >/dev/null 2>&1; then fail "recovery guessed that an unfinished attempt did not commit"; fi
    write_fixture_environment 192.0.2.21
    write_fixture_dns 192.0.2.21
    configure_pending_validate_recovery_inputs
    configure_pending_adopt_target >/dev/null
    CONFIGURE_PUBLICATION_COMPLETE=1
    if configure_pending_finish_before_activation >/dev/null 2>&1; then fail "recovery cleared intent before the target profile existed"; fi
    mkdir -p "$UI_DIR/generation"
    ln -s generation "$UI_DIR/current"
    printf 'domain=dot.example.test\ngateway_ipv4=192.0.2.20\n' > "$UI_DIR/generation/$UI_GENERATION_PROFILE_INPUTS"
    if configure_pending_finish_before_activation >/dev/null 2>&1; then fail "recovery accepted the old profile gateway"; fi
    printf 'domain=dot.example.test\ngateway_ipv4=192.0.2.21\n' > "$UI_DIR/generation/$UI_GENERATION_PROFILE_INPUTS"
    configure_pending_finish_before_activation || fail "completed target did not clear intent"
    assert_pending_absent "completed target"
)
(
    publish_fixture proven-uncommitted
    configure_pending_finish_before_activation || fail "same-process unchanged pre-commit failure cannot clear its intent"
    assert_pending_absent "proven uncommitted attempt"
)
pass "completion validates target files; only the original invocation may prove a pre-commit failure"

# Change only fixed test paths and the wait limit in the shipped helper. Its
# actual main, ACK publication, record binding, release loop, and exit behavior
# execute in a separate OS process without calling systemd.
make_gate_helper() {
    LOCK_TEST_ROOT="$CONF_DIR/runtime"
    HELPER="$CONF_DIR/gate-helper.sh"
    sed -e "s|^LOCK_ROOT=/run/5gpn$|LOCK_ROOT=$LOCK_TEST_ROOT|" \
        -e "s|^PUBLICATION_ROOT=/etc/5gpn$|PUBLICATION_ROOT=$CONF_DIR|" \
        -e 's/^GATE_MAX_WAIT_SECONDS=2100$/GATE_MAX_WAIT_SECONDS=10/' \
        "$ROOT/scripts/configure-runtime-gate.sh" > "$HELPER"
}
publish_fixture boot-pending
make_gate_helper
[[ ! -e "$LOCK_TEST_ROOT" ]] || fail "boot fixture unexpectedly has runtime state"
for command in wait assert-clear; do
    if bash "$HELPER" "$command" > "$CONF_DIR/helper-output" 2>&1; then fail "boot $command accepted pending intent with no runtime directory"; fi
    grep -q 'persistent configure publication is incomplete' "$CONF_DIR/helper-output" \
        || fail "boot refusal did not explain persistent recovery"
done
configure_pending_clear
bash "$HELPER" wait || fail "ordinary boot was blocked without any pending state"
printf 'partial\n' > "$CONF_DIR/.configure-publication.partial"
if bash "$HELPER" wait >/dev/null 2>&1; then fail "boot accepted staging-only publication residue"; fi
pass "the real helper refuses unfinished publication even when all runtime state is absent"

for clear_before_release in no yes; do
    publish_fixture "release-$clear_before_release"
    make_gate_helper
    mkdir -m 0700 "$LOCK_TEST_ROOT"
    token=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
    printf 'version=1\ntoken=%s\nunit=5gpn-mihomo.service\n' "$token" > "$LOCK_TEST_ROOT/configure-runtime-gate"
    chmod 0600 "$LOCK_TEST_ROOT/configure-runtime-gate"
    INVOCATION_ID=0123456789abcdef0123456789abcdef bash "$HELPER" wait > "$CONF_DIR/helper-output" 2>&1 &
    HELPER_PID=$!
    for attempt in {1..100}; do
        [[ ! -f "$LOCK_TEST_ROOT/configure-runtime-gate.ack" ]] || break
        kill -0 "$HELPER_PID" 2>/dev/null || fail "helper exited before acknowledging the active gate"
        sleep 0.02
    done
    [[ -f "$LOCK_TEST_ROOT/configure-runtime-gate.ack" ]] || fail "helper did not acknowledge its gate"
    kill -0 "$HELPER_PID" 2>/dev/null || fail "helper did not wait for a release"
    if [[ "$clear_before_release" == yes ]]; then configure_pending_clear; fi
    printf 'version=1\ntoken=%s\n' "$token" > "$LOCK_TEST_ROOT/release-candidate"
    chmod 0600 "$LOCK_TEST_ROOT/release-candidate"
    mv "$LOCK_TEST_ROOT/release-candidate" "$LOCK_TEST_ROOT/configure-runtime-gate.release"
    rc=0
    wait "$HELPER_PID" || rc=$?
    HELPER_PID=""
    if [[ "$clear_before_release" == yes ]]; then
        [[ "$rc" == 0 ]] || fail "helper refused a matching release after durable intent clearing"
    else
        [[ "$rc" != 0 && -f "$PENDING" ]] || fail "release bypassed the outstanding persistent publication"
    fi
done
pass "the real helper waits for its release and refuses release across a persistent intent"

# Exercise the real configure entry and certificate/profile transaction with
# already-published dns.env and DNS target values. The external Core/systemd
# gates and profile rendering are fixtures; target manifests and publication
# records are actual files, and the real intent loader/adopter/finisher run.
(
    publish_fixture main-repair
    write_fixture_environment 192.0.2.21
    write_fixture_dns 192.0.2.21
    EVENTS="$CONF_DIR/events"
    : > "$EVENTS"
    BASE_DIR="$CONF_DIR/runtime-backend"
    SCRIPT_DIR="$BASE_DIR"
    mkdir -p "$BASE_DIR"
    RELEASE_CHANNEL_EXPLICIT=0
    activate_verified_installed_gum() { :; }
    configure_install_tui() { fail "recovery asked for a new configuration instead of retaining the confirmed target"; }
    configure_require_current_deployment() {
        [[ "$CONFIGURE_PENDING_REPAIR" == 1 ]] || fail "main preflight ran without loading pending intent"
        configure_pending_validate_recovery_inputs || return 1
        configure_pending_prepare_recovery_runtime
    }
    configure_force_runtime_inactive_for_gate() { printf 'inactive\n' >> "$EVENTS"; }
    configure_repair_runtime_gate_link_residue() { :; }
    configure_revalidate_selected_operator_config() { configure_assert_operator_config_revision; }
    configure_require_selected_dependencies() { :; }
    configure_preflight_selected_runtime_helpers() { :; }
    configure_capture_certificate_selection() { :; }
    configure_assert_certificate_selection() { :; }
    configure_collect_pending_cf_token() { :; }
    configure_assert_runtime_state_before_publication() { :; }
    acquire_configure_node_lock() { CONFIGURE_NODE_LOCK_HELD=1; }
    release_configure_node_lock() { CONFIGURE_NODE_LOCK_HELD=0; }
    acquire_install_cert_lock() { INSTALL_CERT_LOCK_HELD=1; }
    release_install_cert_lock() { INSTALL_CERT_LOCK_HELD=0; }
    restore_global_certbot_timer() { :; }
    validate_existing_runtime_documents() {
        VALIDATED_DNS_SOURCE_REVISION="$(sha256sum "$FIVEGPN_STATE_DIR/dns.json" | awk '{print $1}')"
    }
    prepare_ios_profile() {
        [[ "$CONFIGURE_PROFILE_CHANGED" == 1 ]] || fail "main forgot the outstanding profile effect"
        printf 'prepare-profile\n' >> "$EVENTS"
        UI_GENERATION_CANDIDATE="$UI_DIR/target"
        mkdir -p "$UI_GENERATION_CANDIDATE"
        printf 'domain=%s\ngateway_ipv4=%s\n' "$DOT_DOMAIN" "$GATEWAY_IP" \
            > "$UI_GENERATION_CANDIDATE/$UI_GENERATION_PROFILE_INPUTS"
    }
    publish_ios_profile() {
        [[ -f "$PENDING" ]] || fail "profile published without its persistent intent"
        printf 'publish-profile\n' >> "$EVENTS"
        ln -s target "$UI_DIR/current"
        UI_GENERATION_CANDIDATE=""
        UI_GENERATION_COMMIT_STATE=committed
    }
    load_ui_generation_helper() { :; }
    _ui_generation_current_only_is_safe() { [[ -f "$1/current/$UI_GENERATION_PROFILE_INPUTS" ]]; }
    configure_validate_runtime_before_start() {
        printf 'validate-target\n' >> "$EVENTS"
        jq -e --arg gateway "$GATEWAY_IP" '.gateway == $gateway' "$FIVEGPN_STATE_DIR/dns.json" >/dev/null
    }
    configure_quiesce_runtime_for_gateway() {
        CONFIGURE_RUNTIME_FENCE_ATTEMPTED=1
        CONFIGURE_RUNTIME_FENCED_BY_US=1
        CONFIGURE_RUNTIME_QUIESCED_BY_US=0
        printf 'quiesce\n' >> "$EVENTS"
    }
    configure_update_runtime_fence_restore_entitlement() { :; }
    configure_read_mihomo_runtime_state() { CONFIGURE_MIHOMO_ACTIVE_STATE=inactive; }
    configure_release_runtime_start_fence() {
        [[ ! -e "$PENDING" ]] || fail "runtime release preceded durable intent clearing"
        printf 'release-inactive\n' >> "$EVENTS"
    }
    read_exact_systemd_unit_state() {
        SYSTEMD_UNIT_LOAD_STATE=loaded
        SYSTEMD_UNIT_ACTIVE_STATE=inactive
    }
    systemctl() { fail "recovery called systemctl instead of preserving the stopped runtime"; }
    configure_installation > "$CONF_DIR/main-output" 2>&1 \
        || { cat "$CONF_DIR/main-output" >&2; fail "main could not finish the previously confirmed transaction"; }
    grep -qx publish-profile "$EVENTS" || fail "main skipped the pending profile when dns.env already matched"
    assert_pending_absent "successful main recovery"
    [[ "$(head -1 "$EVENTS")" == inactive ]] || fail "main recovery did not establish stopped runtime first"
    grep -qx validate-target "$EVENTS" || fail "main cleared recovery without target validation"
    grep -q '^ok: Installed configuration update complete\.$' "$CONF_DIR/main-output" \
        || fail "main did not report complete target publication"
)
pass "main replays pending profile effects, validates completion, and preserves the stopped runtime"

printf 'configure persistent publication: PASS\n'
