#!/usr/bin/env bash
#
# Build, sign and install this yabai fork on Philippe's Mac (Apple Silicon, SIP disabled).
#
#   ./scripts/install-local.sh        (or: make install-local)
#
# Re-run it after every pull or local change. Every step checks what is already in place,
# so a second run only rebuilds, reinstalls and reloads.
#
#   1. creates a self-signed "yabai-cert" code-signing identity in the login keychain (once)
#   2. builds yabai and signs it with that identity
#   3. removes the Homebrew yabai and the stale com.koekeishiya.yabai launch agent (once)
#   4. installs the binary to /usr/local/bin/yabai
#   5. pins the passwordless `sudo yabai --load-sa` rule to the new binary's hash
#   6. grants Accessibility to builds signed with "yabai-cert" (written straight to the TCC database)
#   7. installs and loads the scripting addition into Dock.app
#   8. (re)starts the launchd service
#   9. switches to the next space and back to prove `space --focus` works
#

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
YABAI_BIN="${YABAI_BIN:-/usr/local/bin/yabai}"
CERT_NAME="${CERT_NAME:-yabai-cert}"
KEYCHAIN="${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

SERVICE_LABEL="com.asmvik.yabai"
SERVICE_PLIST="$HOME/Library/LaunchAgents/$SERVICE_LABEL.plist"
LEGACY_LABEL="com.koekeishiya.yabai"
LEGACY_PLIST="$HOME/Library/LaunchAgents/$LEGACY_LABEL.plist"
SUDOERS_FILE="/private/etc/sudoers.d/yabai"
TCC_DB="/Library/Application Support/com.apple.TCC/TCC.db"
ERR_LOG="/tmp/yabai_$USER.err.log"
BUILD_LOG="${TMPDIR:-/tmp}/yabai-install-local.build.log"
BACKUP_DIR="$HOME/.local/share/yabai-install-local"
SETTINGS_ACCESSIBILITY="x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"

bold=$'\033[1m'; blue=$'\033[1;34m'; green=$'\033[1;32m'; yellow=$'\033[1;33m'; red=$'\033[1;31m'; reset=$'\033[0m'
step() { printf '\n%s==>%s %s%s%s\n' "$blue" "$reset" "$bold" "$*" "$reset"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %s✓%s %s\n' "$green" "$reset" "$*"; }
warn() { printf '    %s!%s %s\n' "$yellow" "$reset" "$*" >&2; }
die()  { printf '\n%s✗ %s%s\n' "$red" "$*" "$reset" >&2; exit 1; }

# ---------------------------------------------------------------------------------------------
# helpers

dock_pid()       { pgrep -x -u "$UID" Dock | head -1 || true; }
daemon_is_up()   { "$YABAI_BIN" -m query --displays >/dev/null 2>&1; }
file_size()      { if [[ -f "$1" ]]; then echo $(( $(wc -c < "$1") )); else echo 0; fi; }
space_index()    { "$YABAI_BIN" -m query --spaces index --space 2>/dev/null | tr -dc '0-9'; }

wait_for_daemon() {
    local tries=$(( $1 * 2 ))
    while (( tries-- > 0 )); do
        daemon_is_up && return 0
        sleep 0.5
    done
    return 1
}

# Wait for a Dock process other than $1, then give it time to build its Spaces model; the
# payload reads that model when it is injected, so injecting too early leaves it unusable.
wait_for_new_dock() {
    local old_pid="$1" pid _
    for _ in $(seq 1 60); do
        pid="$(dock_pid)"
        if [[ -n "$pid" && "$pid" != "$old_pid" ]]; then
            sleep 3
            return 0
        fi
        sleep 0.5
    done
    die "Dock.app did not come back after restarting"
}

stop_service() {
    launchctl bootout "gui/$UID/$SERVICE_LABEL" >/dev/null 2>&1 || return 0
    local _
    for _ in $(seq 1 20); do
        launchctl print "gui/$UID/$SERVICE_LABEL" >/dev/null 2>&1 || return 0
        sleep 0.25
    done
}

start_service_quietly() {
    "$YABAI_BIN" --start-service >/dev/null 2>&1 || true
}

# Same lookup order as yabai itself (src/misc/helpers.h: get_config_file).
active_config_file() {
    local f
    for f in ${XDG_CONFIG_HOME:+"$XDG_CONFIG_HOME/yabai/yabairc"} "$HOME/.config/yabai/yabairc" "$HOME/.yabairc"; do
        if [[ -f "$f" ]]; then echo "$f"; return; fi
    done
}

installed_osax_version() {
    plutil -extract CFBundleVersion raw /Library/ScriptingAdditions/yabai.osax/Contents/Info.plist 2>/dev/null || true
}

# ---------------------------------------------------------------------------------------------
# steps

preflight() {
    step "Checking this machine"
    [[ $EUID -ne 0 ]] || die "Run this as your normal user, not with sudo (it needs your keychain and launchd session)."
    [[ "$(uname -m)" == "arm64" ]] || die "Expected an Apple Silicon Mac."
    xcrun --find clang >/dev/null 2>&1 || die "Xcode command line tools are missing: xcode-select --install"

    local sip bootargs
    sip="$(csrutil status 2>/dev/null || true)"
    bootargs="$(sysctl -n kern.bootargs 2>/dev/null || true)"
    if [[ "$sip" == *disabled* ]]; then ok "SIP disabled"; else warn "SIP looks enabled; the scripting addition will not load."; fi
    if [[ "$bootargs" == *-arm64e_preview_abi* ]]; then ok "boot-arg -arm64e_preview_abi set"; else warn "boot-arg missing: sudo nvram boot-args=-arm64e_preview_abi, then reboot"; fi

    info "sudo is needed for /usr/local/bin, the sudoers rule and the scripting addition."
    sudo -v || die "sudo authentication failed"
    ( while kill -0 "$$" 2>/dev/null; do sudo -n true; sleep 45; done ) >/dev/null 2>&1 &
    SUDO_KEEPALIVE_PID=$!
    trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT
}

ensure_signing_identity() {
    step "Code-signing identity \"$CERT_NAME\""
    if security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -qF "\"$CERT_NAME\""; then
        ok "found in $(basename "$KEYCHAIN")"
        return
    fi

    info "creating a self-signed code-signing certificate (valid for 10 years)..."
    (
        tmp="$(mktemp -d)"
        trap 'rm -rf "$tmp"' EXIT
        export P12_PASS; P12_PASS="$(/usr/bin/openssl rand -hex 16)"

        /usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
            -keyout "$tmp/key.pem" -out "$tmp/cert.pem" -subj "/CN=$CERT_NAME" \
            -addext "basicConstraints=critical,CA:false" \
            -addext "keyUsage=critical,digitalSignature" \
            -addext "extendedKeyUsage=critical,codeSigning" >/dev/null 2>&1
        /usr/bin/openssl pkcs12 -export -name "$CERT_NAME" -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
            -out "$tmp/cert.p12" -passout env:P12_PASS
        security import "$tmp/cert.p12" -k "$KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign >/dev/null
    ) || die "could not create the \"$CERT_NAME\" identity"

    ok "created; if macOS asks whether codesign may use the key, choose \"Always Allow\""
}

build_and_sign() {
    local rev
    rev="$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD)@$(git -C "$REPO_DIR" rev-parse --short HEAD)"
    if [[ -n "$(git -C "$REPO_DIR" status --porcelain -- src makefile)" ]]; then rev="$rev+local changes"; fi
    step "Building yabai ($rev)"

    # `clean` also drops the generated payload sources, so payload changes are always rebuilt.
    if ! make -C "$REPO_DIR" clean install >"$BUILD_LOG" 2>&1; then
        tail -30 "$BUILD_LOG" >&2
        die "build failed (full log: $BUILD_LOG)"
    fi
    ok "built $("$REPO_DIR/bin/yabai" --version)"

    codesign --force --sign "$CERT_NAME" --keychain "$KEYCHAIN" "$REPO_DIR/bin/yabai" >/dev/null 2>&1 \
        || die "codesign failed; was access to the \"$CERT_NAME\" key denied?"
    codesign --display --requirements - "$REPO_DIR/bin/yabai" 2>/dev/null | grep -q "certificate leaf" \
        || die "the binary is not signed with \"$CERT_NAME\""
    ok "signed with \"$CERT_NAME\""
}

remove_old_installs() {
    step "Removing old installations"
    local removed=0

    if command -v brew >/dev/null 2>&1 && brew list --formula yabai >/dev/null 2>&1; then
        stop_service
        brew uninstall --formula yabai >/dev/null
        ok "uninstalled Homebrew yabai"
        removed=1
    fi

    if [[ -f "$LEGACY_PLIST" ]]; then
        launchctl bootout "gui/$UID/$LEGACY_LABEL" >/dev/null 2>&1 || true
        mkdir -p "$BACKUP_DIR"
        mv "$LEGACY_PLIST" "$BACKUP_DIR/"
        ok "disabled the stale $LEGACY_LABEL launch agent (plist moved to $BACKUP_DIR)"
        removed=1
    fi

    (( removed )) || ok "nothing to remove"
}

install_binary() {
    step "Installing $YABAI_BIN"
    stop_service
    sudo mkdir -p "$(dirname "$YABAI_BIN")"
    sudo install -m 0755 -o root -g wheel "$REPO_DIR/bin/yabai" "$YABAI_BIN"
    ok "installed $("$YABAI_BIN" --version)"
}

install_sudoers_rule() {
    step "Passwordless \`sudo yabai --load-sa\`"
    local hash rule current tmp
    hash="$(shasum -a 256 "$YABAI_BIN" | cut -d ' ' -f 1)"
    rule="$USER ALL=(root) NOPASSWD: sha256:$hash $YABAI_BIN --load-sa"
    current="$(sudo cat "$SUDOERS_FILE" 2>/dev/null || true)"

    if [[ "$current" == "$rule" ]]; then
        ok "already pinned to this build"
        return
    fi

    tmp="$(mktemp)"
    printf '%s\n' "$rule" > "$tmp"
    if ! sudo visudo -cqf "$tmp"; then
        rm -f "$tmp"
        die "the generated sudoers rule did not validate; $SUDOERS_FILE was left untouched"
    fi
    sudo install -m 0440 -o root -g wheel "$tmp" "$SUDOERS_FILE"
    rm -f "$tmp"
    ok "pinned to sha256:${hash:0:16}..."
}

show_sa_log() {
    /usr/bin/log show --start "$1" --style compact --predicate 'process == "Dock" AND eventMessage CONTAINS "[yabai-sa]"' 2>/dev/null \
        | sed -n 's/.*\[yabai-sa\] /      dock: /p' | tail -12 || true
}

load_scripting_addition() {
    step "Scripting addition (Dock.app payload)"
    local since attempt before
    since="$(date '+%Y-%m-%d %H:%M:%S')"

    # Reinstall on every run: --load-sa only compares version strings, so a rebuilt payload that
    # kept the same OSAX_VERSION would otherwise never reach the Dock. With nothing installed,
    # --load-sa writes the payload from this build and asks the Dock to quit (asynchronously).
    sudo "$YABAI_BIN" --uninstall-sa >/dev/null 2>&1 || true
    before="$(dock_pid)"
    sudo "$YABAI_BIN" --load-sa || die "could not install the scripting addition"
    info "installed payload $(installed_osax_version); waiting for the Dock to restart..."
    wait_for_new_dock "$before"

    # Now --load-sa injects the payload and only succeeds once it reports every Dock hook it needs.
    for attempt in 1 2 3; do
        if sudo "$YABAI_BIN" --load-sa; then
            ok "payload $(installed_osax_version) loaded into the Dock"
            show_sa_log "$since"
            return
        fi

        warn "load attempt $attempt failed; restarting the Dock and retrying..."
        before="$(dock_pid)"
        killall Dock >/dev/null 2>&1 || true
        wait_for_new_dock "$before"
    done

    show_sa_log "$since"
    die "could not load the scripting addition (Dock log above)"
}

#
# yabai's Accessibility grant is one row in the system TCC database: keyed by path, and pinned to
# the binary's designated requirement, `identifier "com.asmvik.yabai" and certificate leaf = H"…"`.
# Every build signed with "yabai-cert" satisfies it, so rebuilds keep the grant. With SIP disabled,
# root can write that row directly: the same row System Settings stores when you switch yabai on
# (columns copied from one it wrote). tccd notices the change by itself.
#

tcc_grant_sql() {
    local client="$1" csreq_hex="$2"
    cat <<SQL
INSERT OR REPLACE INTO access
    (service, client, client_type, auth_value, auth_reason, auth_version, csreq,
     indirect_object_identifier_type, indirect_object_identifier, flags, last_modified, boot_uuid, last_reminded)
VALUES
    ('kTCCServiceAccessibility', '$client', 1, 2, 4, 1, X'$csreq_hex',
     0, 'UNUSED', 0, CAST(strftime('%s','now') AS INTEGER), 'UNUSED', 0);
SQL
}

ensure_accessibility_grant() {
    step "Accessibility permission"
    local requirement blob hex current
    requirement="$(codesign --display --requirements - "$YABAI_BIN" 2>/dev/null | sed -n 's/^designated => //p')"
    [[ "$requirement" == *"certificate leaf"* ]] || die "$YABAI_BIN is not signed with \"$CERT_NAME\""

    blob="$(mktemp)"
    if ! csreq -r="$requirement" -b "$blob"; then
        rm -f "$blob"
        die "could not compile the code requirement: $requirement"
    fi
    hex="$(xxd -p "$blob" | tr -d '\n' | tr 'a-f' 'A-F')"
    rm -f "$blob"

    current="$(sudo /usr/bin/sqlite3 "$TCC_DB" \
        "SELECT auth_value || ':' || hex(csreq) FROM access WHERE service = 'kTCCServiceAccessibility' AND client = '$YABAI_BIN' AND client_type = 1;" 2>/dev/null || true)"
    if [[ "$current" == "2:$hex" ]]; then
        ok "already granted to builds signed with \"$CERT_NAME\""
        return
    fi

    if tcc_grant_sql "$YABAI_BIN" "$hex" | sudo /usr/bin/sqlite3 "$TCC_DB" 2>/dev/null; then
        ok "granted to builds signed with \"$CERT_NAME\" (they keep it across rebuilds)"
    else
        warn "could not write the TCC database; you will be asked to switch yabai on in System Settings"
    fi
}

# Fallback for when the direct grant did not take (e.g. a macOS update changed the TCC schema).
grant_accessibility_interactively() {
    warn "macOS still denies yabai Accessibility access."
    stop_service

    # Drop our row so yabai's own request re-registers it the way System Settings expects.
    sudo /usr/bin/sqlite3 "$TCC_DB" \
        "DELETE FROM access WHERE service = 'kTCCServiceAccessibility' AND client = '$YABAI_BIN';" 2>/dev/null \
        || warn "could not edit the TCC database; select yabai in the list and remove it with the − button first"

    # yabai asks for access again (adding itself to the list, switched off) and exits.
    start_service_quietly
    sleep 1
    open "$SETTINGS_ACCESSIBILITY"

    local attempt
    for attempt in 1 2 3; do
        printf '\n    %s→ In System Settings › Privacy & Security › Accessibility, turn yabai ON, then press Enter.%s ' "$bold" "$reset"
        read -r _ </dev/tty || true
        stop_service
        start_service_quietly
        if wait_for_daemon 10; then
            ok "Accessibility granted"
            return
        fi
        warn "still no access. If yabai is not listed, click +, press ⌘⇧G and enter $YABAI_BIN"
    done

    die "yabai still has no Accessibility access"
}

start_service() {
    step "yabai service"
    if [[ -f "$SERVICE_PLIST" ]]; then
        local program
        program="$(plutil -extract ProgramArguments.0 raw "$SERVICE_PLIST" 2>/dev/null || true)"
        if [[ "$program" != "$YABAI_BIN" ]]; then
            info "service points at ${program:-?}; reinstalling it for $YABAI_BIN"
            stop_service
            rm -f "$SERVICE_PLIST"
        fi
    fi
    [[ -f "$SERVICE_PLIST" ]] || "$YABAI_BIN" --install-service

    local log_offset
    log_offset="$(file_size "$ERR_LOG")"
    stop_service
    start_service_quietly

    if wait_for_daemon 10; then
        ok "running (pid $(pgrep -x -u "$UID" yabai | head -1))"
    elif tail -c +"$(( log_offset + 1 ))" "$ERR_LOG" 2>/dev/null | grep -q "accessibility"; then
        grant_accessibility_interactively
        ok "running (pid $(pgrep -x -u "$UID" yabai | head -1))"
    else
        tail -20 "$ERR_LOG" >&2 || true
        die "yabai did not start (log: $ERR_LOG)"
    fi
}

test_space_switching() {
    step "Testing \`yabai -m space --focus\`"
    local before after dir back
    before="$(space_index)"

    if "$YABAI_BIN" -m space --focus next >/dev/null 2>&1; then
        dir=next; back=prev
    elif "$YABAI_BIN" -m space --focus prev >/dev/null 2>&1; then
        dir=prev; back=next
    else
        warn "skipped: there is only one space"
        return
    fi

    sleep 0.5
    after="$(space_index)"
    "$YABAI_BIN" -m space --focus "$back" >/dev/null 2>&1 || true

    if [[ -n "$after" && "$after" != "$before" ]]; then
        ok "switched from space $before to $after and back"
    else
        die "space --focus $dir reported success, but the active space did not change (still $before)"
    fi
}

check_config() {
    step "Config"
    local rc
    rc="$(active_config_file)"
    if [[ -z "$rc" ]]; then
        warn "no yabairc found"
        return
    fi

    if grep -Eq '^[[:space:]]*sudo yabai --load-sa' "$rc" &&
       grep -Eq '^[[:space:]]*yabai -m signal --add event=dock_did_restart' "$rc"; then
        ok "$rc reloads the scripting addition at startup and after Dock restarts"
    else
        warn "$rc does not reload the scripting addition, so space switching breaks after a"
        warn "reboot or Dock restart. Add these lines near the top:"
        info '  yabai -m signal --add event=dock_did_restart action="sudo yabai --load-sa"'
        info '  sudo yabai --load-sa'
    fi
}

main() {
    preflight
    ensure_signing_identity
    build_and_sign
    remove_old_installs
    install_binary
    install_sudoers_rule
    ensure_accessibility_grant
    load_scripting_addition
    start_service
    test_space_switching
    check_config
    step "Done: $("$YABAI_BIN" --version) is installed and running"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
