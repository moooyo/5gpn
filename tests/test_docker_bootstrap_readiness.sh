#!/usr/bin/env bash
# Behavioral tests for the versioned acceptance bootstrap phase without Docker.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d /tmp/5gpn-bootstrap-readiness.XXXXXX)"
printf '5gpn-bootstrap-readiness-test-v1\n' > "$TMP/.5gpn-test-owned"
cleanup() {
    [[ "$TMP" =~ ^/tmp/5gpn-bootstrap-readiness\.[[:alnum:]]{6}$ \
       && "$(realpath -e -- "$TMP")" == "$TMP" \
       && -f "$TMP/.5gpn-test-owned" && ! -L "$TMP/.5gpn-test-owned" ]] || return 1
    printf '5gpn-bootstrap-readiness-test-v1\n' | cmp -s - "$TMP/.5gpn-test-owned" || return 1
    rm -rf -- "$TMP"
}
trap cleanup EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

bootstrap_function="$(sed -n '/^wait_for_candidate_bootstrap()/,/^}/p' \
    "$ROOT/tests/container-acceptance.sh")"
[[ -n "$bootstrap_function" ]] || fail "the acceptance bootstrap function is missing"
eval "$bootstrap_function"

run_case() (
    local scenario="$1" expected="$2" status=0
    local case_root="$TMP/$scenario"
    mkdir "$case_root"
    printf '0\n' > "$case_root/clock"
    printf '0\n' > "$case_root/inspections"
    printf '0\n' > "$case_root/api-calls"
    CONTAINER=candidate
    SECONDS=0

    # Advance the shell's real deadline variable without spending five minutes
    # per negative case. Docker responses read the same deterministic clock.
    sleep() {
        local increment=37
        [[ "$scenario" != never && "$scenario" != name-rebound ]] || increment=100
        [[ "$scenario" != api-failure ]] || increment=1
        SECONDS=$((SECONDS + increment))
        printf '%s\n' "$SECONDS" > "$case_root/clock"
    }
    timeout() {
        [[ "$1" == --signal=KILL && "$2" =~ ^[1-5]$ ]] \
            || fail "a Docker observation has no bounded positive timeout"
        shift 2
        "$@"
    }
    docker() {
        local action="$1" count clock target running=true restart=0 pid=4242
        local id=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
        shift
        target="$1"
        if [[ "$action" == inspect ]]; then
            [[ "$1" == candidate ]] || fail "bootstrap inspected an unrelated container"
        else
            # A name can briefly refer to a different container between the
            # two inspections; only the first immutable ID may supply readiness.
            if [[ "$scenario" == name-rebound ]]; then
                [[ "$target" == candidate || "$target" == "$id" ]] \
                    || fail "PID 1 readiness used an unrelated container"
            else
                [[ "$target" == "$id" ]] || fail "PID 1 readiness used a mutable container name"
            fi
        fi
        shift
        case "$action" in
            inspect)
                [[ $# == 0 ]] || fail "unexpected Docker inspect arguments"
                count="$(cat "$case_root/inspections")"
                count=$((count + 1))
                printf '%s\n' "$count" > "$case_root/inspections"
                if ((count >= 2)); then
                    case "$scenario" in
                        exited|exit-after-exec) running=false; pid=0 ;;
                        restarted|restart-after-exec) restart=1 ;;
                        replaced) id=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ;;
                        pid-changed) pid=4343 ;;
                        inspect-failure) return 1 ;;
                    esac
                fi
                printf '[{"Id":"%s","State":{"Running":%s,"Pid":%s},"RestartCount":%s}]\n' \
                    "$id" "$running" "$pid" "$restart"
                ;;
            exec)
                [[ "$*" == '/bin/readlink /proc/1/exe' ]] \
                    || fail "bootstrap did more than observe the PID 1 executable"
                clock="$(cat "$case_root/clock")"
                case "$scenario" in
                    slow)
                        if ((clock >= 111)); then
                            printf '/opt/5gpn/bin/5gpn-mihomo\n'
                        else
                            printf '/usr/bin/bash\n'
                        fi
                        ;;
                    ready|api-failure|exit-after-exec|restart-after-exec)
                        printf '/opt/5gpn/bin/5gpn-mihomo\n' ;;
                    wrong-executable)
                        printf '/opt/5gpn/bin/5gpn-mihomo-worker\n' ;;
                    name-rebound)
                        # Only the name temporarily points to a ready B. Both
                        # inspections still return the original, unready A.
                        if [[ "$target" == candidate ]]; then
                            printf '/opt/5gpn/bin/5gpn-mihomo\n'
                        else
                            printf '/usr/bin/bash\n'
                        fi
                        ;;
                    *) printf '/usr/bin/bash\n' ;;
                esac
                ;;
            *) fail "unexpected Docker operation: $action" ;;
        esac
    }

    wait_for_candidate_bootstrap > "$case_root/bootstrap.log" 2>&1 || status=$?
    if [[ "$expected" == success ]]; then
        [[ "$status" == 0 ]] || { cat "$case_root/bootstrap.log"; fail "$scenario was rejected"; }
        [[ "$(cat "$case_root/inspections")" -ge 2 ]] \
            || fail "$scenario returned without rechecking identity after exec"
        if [[ "$scenario" == slow ]]; then
            [[ "$(cat "$case_root/clock")" -ge 111 && "$SECONDS" -lt 300 ]] \
                || fail "slow bootstrap did not cross the former readiness window"
        fi
    else
        [[ "$status" != 0 ]] || fail "$scenario bootstrap was accepted"
        case "$scenario" in
            never|wrong-executable|name-rebound)
                grep -Fq 'within 300 seconds' "$case_root/bootstrap.log" \
                    || fail "$scenario did not stop at the bootstrap deadline" ;;
            *)
                [[ "$(cat "$case_root/inspections")" == 2 && "$SECONDS" -lt 300 ]] \
                    || fail "$scenario did not fail at its first observable state change" ;;
        esac
    fi

    if [[ "$scenario" == api-failure ]]; then
        FIVEGPN_ACCEPTANCE_INTERNAL=5gpn-container-acceptance-v2
        FIVEGPN_PROBE_CONTAINER=candidate
        FIVEGPN_PROBE_CONTROLLER_HOST=console.example.test
        FIVEGPN_PROBE_CONTROLLER_PORT=443
        FIVEGPN_PROBE_CONTROLLER_PINNED_PUBKEY=sha256//aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa=
        # shellcheck source=docker/probe-lib.sh
        source "$ROOT/tests/docker/probe-lib.sh"
        api_request() {
            local calls
            calls="$(cat "$case_root/api-calls")"
            printf '%s\n' "$((calls + 1))" > "$case_root/api-calls"
            return 1
        }
        if (wait_for_authenticated_capabilities) > "$case_root/api.log" 2>&1; then
            fail "entering mihomo bypassed authenticated API readiness"
        fi
        [[ "$(cat "$case_root/api-calls")" == 90 ]] \
            || fail "bootstrap changed the existing authenticated API attempt budget"
        grep -Fq 'authenticated capabilities did not become ready' "$case_root/api.log" \
            || fail "API failure lost its separate readiness diagnosis"
    fi
)

for scenario in ready slow; do
    run_case "$scenario" success
done
pass "an exact monolith exec succeeds after a slow healthy bootstrap and a final identity check"
for scenario in exited restarted replaced pid-changed inspect-failure exit-after-exec restart-after-exec; do
    run_case "$scenario" failure
done
pass "exit, restart, replacement, changed PID, and lost inspection fail at the first observation"
for scenario in never wrong-executable name-rebound; do
    run_case "$scenario" failure
done
pass "unfinished bootstrap, lookalike executables, and temporary name replacement fail closed"
run_case api-failure success
pass "authenticated capabilities still fail independently after bootstrap succeeds"
