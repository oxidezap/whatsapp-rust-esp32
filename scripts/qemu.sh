#!/usr/bin/env bash
# Build, image, and run the firmware inside Espressif's QEMU.
#
#   scripts/qemu.sh build          # cargo build --release --features qemu, with sdkconfig.qemu layered in
#   scripts/qemu.sh rebuild        # clean only esp-idf-sys artifacts for this board/profile, then build
#   scripts/qemu.sh image [NAME]   # 16 MB flash image for board NAME (default "a")
#   scripts/qemu.sh run [NAME]     # boot that image; serial on stdout, Ctrl-A X to quit
#   scripts/qemu.sh test           # pair a, reboot it with NVS intact, message b, gate stack floors
#   scripts/qemu.sh all            # build + image + test (what CI runs)
#
# BOARD picks the emulated chip: esp32s3 (default) or esp32c3. Espressif's QEMU
# emulates exactly three ESP32 machines (esp32, esp32c3, esp32s3), which is why
# the ESP32-C5 is built but never booted here. Each board builds into its own
# target/qemu-<board>/ so the two ESP-IDF configurations never share a tree:
#
#   BOARD=esp32c3 scripts/qemu.sh all
#
# Requirements beyond the normal build (see README "Test without hardware"):
#   - Espressif's QEMU fork: qemu-system-xtensa for the S3 (QEMU_XTENSA env var,
#     or on PATH), qemu-system-riscv32 for the C3 (QEMU_RISCV32)
#   - esptool (pip install esptool) for elf2image / merge-bin
#   - esp-idf-nvs-partition-gen (pip) for the provisioning NVS image; the ESP-IDF
#     python env under .embuild already has it and is used when present
#   - the mock server reachable from the host on port 8080 for `test`
#
# Guest networking is QEMU user-mode (slirp): the guest gets 10.0.2.15 by DHCP and
# reaches the host as 10.0.2.2, which is what the firmware's `qemu` feature uses as
# the default WhatsApp server URL. Each board's admin dashboard is forwarded to a
# host port (${ADMIN_PORT:-8081} for "a", one higher per further board), bound to
# loopback only (it has no authentication and can factory-reset or reboot the
# device), so `test` can drive it with curl.
set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/boards.sh

PROFILE="${PROFILE:-release}"
BOARD="${BOARD:-esp32s3}"
board_select "$BOARD" || exit 2
if [[ -z "$BOARD_QEMU_BIN" ]]; then
    echo "board '$BOARD' has no QEMU machine (Espressif's fork emulates esp32, esp32c3 and esp32s3)" >&2
    exit 2
fi
# The directory NAME varies with the board, but its DEPTH must not: sdkconfig.qemu
# points ESP-IDF back at partitions.csv with a relative path that assumes exactly
# this many levels (see the comment there), so a target dir at another depth, or
# an absolute one, would silently lose the custom partition table.
TARGET_DIR="$(board_qemu_target_dir)"
OUT_DIR="$(board_out_dir "$TARGET_DIR" "$PROFILE")"
ELF="$OUT_DIR/whatsapp-esp32"
FLASH_SIZE="${FLASH_SIZE:-16MB}"
ADMIN_PORT="${ADMIN_PORT:-8081}"
ESPTOOL="${ESPTOOL:-esptool}"
# How long each boot may take to report a live WhatsApp connection. QEMU is
# well under real-chip speed for the key generation at first pairing.
TEST_TIMEOUT="${TEST_TIMEOUT:-600}"
# How long a message may take to show up on the other board.
MESSAGE_TIMEOUT="${MESSAGE_TIMEOUT:-90}"

log() { printf '\033[1;34m[qemu.sh]\033[0m %s\n' "$*" >&2; }

# The python that has esp-idf-nvs-partition-gen: the ESP-IDF env esp-idf-sys
# created, or whatever NVS_PYTHON names (CI points it at a venv).
nvs_python() {
    if [[ -n "${NVS_PYTHON:-}" ]]; then
        echo "$NVS_PYTHON"
        return
    fi
    local candidate
    for candidate in .embuild/espressif/python_env/*/bin/python; do
        if [[ -x "$candidate" ]]; then
            echo "$candidate"
            return
        fi
    done
    echo python3
}

flash_image() { echo "$OUT_DIR/flash_image-$1.bin"; }

# The environment cmd_build runs cargo under. cmd_rebuild reuses this exact
# list so its scoped clean selects the same board, profile, and output tree.
qemu_build_env() {
    QEMU_BUILD_ENV=(
        ESP_IDF_VERSION="$BOARD_ESP_IDF_VERSION"
        MCU="$BOARD"
        ESP_IDF_SDKCONFIG_DEFAULTS="$(board_sdkconfig_defaults sdkconfig.qemu)"
        ESP_IDF_TOOLS_INSTALL_DIR="custom:$PWD/.embuild/espressif"
        CARGO_WORKSPACE_DIR="$PWD"
        CARGO_TARGET_DIR="$TARGET_DIR"
    )
}

# Build the selected QEMU board with isolated outputs and shared ESP-IDF tools.
cmd_build() {
    # A separate target dir keeps this build's ESP-IDF configuration (the overlay
    # changes sdkconfig, which reconfigures esp-idf-sys) from clobbering the board
    # build in target/.
    # esp-idf-sys takes the target dir's parent as the "workspace": with a custom
    # target dir every relative path it resolves (the sdkconfig defaults, the
    # ESP-IDF install dir) would land under target/, silently building a default
    # sdkconfig with no PSRAM and no Ethernet, and cloning a second multi-GB
    # ESP-IDF under target/.embuild. So everything is passed absolute, and the
    # repo's own .embuild/espressif is shared; only the qemu flavor's ESP-IDF *build* lands
    # under $TARGET_DIR. (partitions.csv is the one path that has to stay
    # relative; sdkconfig.qemu carries the deeper one.) ESP-IDF pulls in each
    # `<file>.<mcu>` right after the file that brought it in, so the chip
    # overlays (sdkconfig.defaults.esp32c3, sdkconfig.qemu.esp32s3) are picked
    # up here without being named.
    log "building $PROFILE for $BOARD with sdkconfig.qemu into $TARGET_DIR"
    qemu_build_env
    env "${QEMU_BUILD_ENV[@]}" \
        cargo build --locked --profile "$PROFILE" --target "$BOARD_TARGET" --features qemu
    test -f "$ELF"
}

# Regenerate after a partitions.csv change. esp-idf-sys does not track that
# file, so a plain build can reuse a generated table from the old layout.
# This opt-in entry removes only the esp-idf-sys artifacts for the selected
# board and profile, then runs the regular locked build. Nothing else is
# cleaned, and the stale check in cmd_image still guards every image.
cmd_rebuild() {
    qemu_build_env
    env "${QEMU_BUILD_ENV[@]}" \
        cargo clean -p esp-idf-sys --target "$BOARD_TARGET" --profile "$PROFILE"
    cmd_build
}

# The provisioning image for the default `nvs` partition: currently only the
# admin token, when ADMIN_TOKEN is set in the environment. The mock server hands
# each board its own number without any pre-seeding, so no per-board identity is
# needed here; NAME only keeps the two boards' images apart.
nvs_image() {
    local name="$1"
    local out="$OUT_DIR/nvs-$name.bin"
    local csv="$OUT_DIR/nvs-$name.csv"
    cat > "$csv" <<CSV
key,type,encoding,value
wa,namespace,,
CSV
    if [[ -n "${ADMIN_TOKEN:-}" ]]; then
        printf 'admin_token,data,string,"%s"\n' "${ADMIN_TOKEN//\"/\"\"}" >> "$csv"
    fi
    "$(nvs_python)" -m esp_idf_nvs_partition_gen generate "$csv" "$out" 0x6000 >&2
    echo "$out"
}

# Decode the generated partition table and require it to match partitions.csv
# row for row. A table left over from an older layout then fails the image
# build here instead of launching the wrong app slot in QEMU.
verify_partition_table() {
    local table_bin="$1"
    test -f "$table_bin" || { echo "generated partition table missing: $table_bin" >&2; exit 1; }
    python3 - "$table_bin" <<'PY'
import struct, sys

TYPES = {"app": 0x00, "data": 0x01, "bootloader": 0x02, "partition_table": 0x03}
SUBTYPES = {
    0x00: {"factory": 0x00, "test": 0x20},
    0x01: {"ota": 0x00, "phy": 0x01, "nvs": 0x02, "coredump": 0x03,
           "nvs_keys": 0x04, "efuse": 0x05, "undefined": 0x06, "esphttpd": 0x80,
           "fat": 0x81, "spiffs": 0x82, "littlefs": 0x83, "tee_ota": 0x90},
    0x02: {"primary": 0x00, "ota": 0x01, "recovery": 0x02},
    0x03: {"primary": 0x00, "ota": 0x01},
}

def parse_int(text):
    text = text.strip()
    mult = 1
    if text[-1:] in "kK":
        mult, text = 1024, text[:-1]
    elif text[-1:] in "mM":
        mult, text = 1024 * 1024, text[:-1]
    return int(text, 0) * mult

def csv_rows(path):
    rows = []
    for line in open(path):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, ptype, subtype, offset, size, _flags = (f.strip() for f in line.split(","))
        t = TYPES[ptype]
        rows.append((name, t, SUBTYPES[t][subtype], parse_int(offset), parse_int(size)))
    return rows

def bin_rows(path):
    data = open(path, "rb").read()
    rows = []
    for off in range(0, len(data), 32):
        chunk = data[off:off + 32]
        if len(chunk) != 32 or chunk == b"\xff" * 32 or chunk[:2] == b"\xeb\xeb":
            break
        magic, ptype, subtype, offset, size, name, _flags = struct.unpack("<2sBBLL16sL", chunk)
        if magic != b"\xaa\x50":
            break
        rows.append((name.split(b"\x00")[0].decode(), ptype, subtype, offset, size))
    return rows

want = csv_rows("partitions.csv")
got = bin_rows(sys.argv[1])
if got != want:
    print("generated partition table does not match partitions.csv; "
          "it is stale, rerun scripts/qemu.sh rebuild with the same BOARD and PROFILE", file=sys.stderr)
    print(f"csv:    {want}", file=sys.stderr)
    print(f"table:  {got}", file=sys.stderr)
    sys.exit(1)
PY
}

# Assemble firmware and provisioning partitions into a named flash image.
cmd_image() {
    local name="${1:-a}"
    # esp-idf-sys drops the second-stage bootloader and the partition table next to
    # the ELF; the app image is derived from the ELF here. The bootloader,
    # partition table, and provisioning nvs offsets are fixed by partitions.csv.
    # The factory offset comes from partitions.csv as well, read below, so the
    # table stays the single source of truth for where the app lives. The
    # generated table is decoded and compared against partitions.csv before
    # merging, so a stale table from an older build cannot silently pair with
    # the new app. QEMU requires the image to be exactly one of the sizes the
    # emulated flash supports, hence --pad-to-size. The `wa_store` partition
    # starts erased and is written by the firmware itself: QEMU writes the
    # emulated flash back to this file, which is what lets the persistence
    # test reboot the same image.
    local app="$OUT_DIR/whatsapp-esp32.bin" image nvs factory_offset
    image="$(flash_image "$name")"
    factory_offset="$(awk -F, '$2 ~ /app/ && $3 ~ /factory/ { gsub(/[[:space:]]/, "", $4); print $4; exit }' partitions.csv)"
    test -n "$factory_offset" || { echo "no factory partition in partitions.csv" >&2; exit 2; }
    verify_partition_table "$OUT_DIR/partition-table.bin"
    log "factory offset from partitions.csv: $factory_offset"
    log "elf2image -> $app"
    "$ESPTOOL" --chip "$BOARD" elf2image --flash-size "$FLASH_SIZE" -o "$app" "$ELF"
    nvs="$(nvs_image "$name")"
    log "merge-bin -> $image"
    "$ESPTOOL" --chip "$BOARD" merge-bin --pad-to-size "$FLASH_SIZE" -o "$image" \
        0x0 "$OUT_DIR/bootloader.bin" \
        0x8000 "$OUT_DIR/partition-table.bin" \
        0x9000 "$nvs" \
        "$factory_offset" "$app"
    ls -l "$image"
}

# Fills QEMU_CMD, the invocation as an array, so a path with whitespace in
# BOARD_QEMU_BIN or PROFILE stays one argument.
#
# The machine and its memory come from the board's row in scripts/boards.sh.
# `open_eth` is the only NIC model these machines wire up. The serial console is
# the stdio. QEMU_GDB=1 adds a gdb stub on :1234 and holds the CPUs until a
# debugger continues them: `xtensa-esp32s3-elf-gdb <elf> -ex 'target remote :1234'`
# (`riscv32-esp-elf-gdb` on the C3), then `info threads` / `thread apply all bt`
# shows every FreeRTOS task, which is how the hardware-AES stall in
# sdkconfig.qemu was found.
qemu_cmd() {
    local name="$1" port="$2"
    QEMU_CMD=(
        "$BOARD_QEMU_BIN" -nographic "${BOARD_QEMU_MACHINE_ARGS[@]}"
        -drive "file=$(flash_image "$name"),if=mtd,format=raw"
        -nic "user,model=open_eth,hostfwd=tcp:127.0.0.1:${port}-:8081"
        -serial mon:stdio
    )
    if [[ -n "${QEMU_GDB:-}" ]]; then
        QEMU_CMD+=(-s -S)
    fi
}

# Board "a" gets $ADMIN_PORT, "b" the next one, and so on, so a board keeps the
# same admin port whether it is started by `run` or by `test`.
board_port() {
    local name="$1"
    printf '%s' "$((ADMIN_PORT + $(LC_ALL=C printf '%d' "'$name") - $(LC_ALL=C printf '%d' "'a")))"
}

cmd_run() {
    local name="${1:-a}"
    test -f "$(flash_image "$name")" || cmd_image "$name"
    qemu_cmd "$name" "$(board_port "$name")"
    exec "${QEMU_CMD[@]}"
}

# ---- test ------------------------------------------------------------------

# Every QEMU this run started, so the EXIT trap can stop them all. Not `local`
# anywhere: the trap runs after the function that set it has returned, and
# `set -u` would otherwise abort the trap and leave QEMU running.
QEMU_PIDS=()
QEMU_SERIAL_LOGS=()
stop_all() {
    local pid
    for pid in "${QEMU_PIDS[@]:-}"; do
        [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
    done
}

# boot NAME PORT LOG: start a board in the background; sets BOOT_PID.
boot() {
    local name="$1" port="$2" serial="$3"
    test -f "$(flash_image "$name")" || cmd_image "$name"
    : > "$serial"
    log "booting board $name (admin on 127.0.0.1:$port); serial log at $serial"
    qemu_cmd "$name" "$port"
    "${QEMU_CMD[@]}" > "$serial" 2>&1 < /dev/null &
    BOOT_PID=$!
    QEMU_PIDS+=("$BOOT_PID")
    QEMU_SERIAL_LOGS+=("$serial")
}

stop() {
    local pid="$1"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

# The signatures that mean the firmware died rather than merely fell behind.
CRASH_RE='RUST PANIC|Guru Meditation|abort\(\) was called|rst:0x[0-9a-f]+ \((TG[01]WDT|RTCWDT|PANIC)|WS send error:.*32512'

# crash_context LOG: print the serial around the crash signature.
#
# `tail` alone is not enough to diagnose a crash: an ESP32 panic dumps
# registers plus hundreds of lines of stack hex, so the tail is all hexdump
# and the one line that says *why* -- "memory allocation of N bytes failed",
# a panic message, the heap reading logged beside it -- has already scrolled
# past. Anchor on the signature and show what came before it instead.
crash_context() {
    local serial="$1" line from
    line=$(grep -n -m1 -E "$CRASH_RE" "$serial" | cut -d: -f1)
    [[ -n "$line" ]] || return 0
    from=$(( line > 60 ? line - 60 : 1 ))
    log "--- serial lines $from-$line, ending at the crash signature ---"
    sed -n "${from},${line}p" "$serial"
    log "--- end crash context ---"
}

# decode_crash LOG: resolve panic addresses to function names with the ELF
# symtab (pure python3, no ESP toolchain needed) and append the report to
# qemu-panic-decoded.log, which the CI artifact glob already uploads. Never
# fails: a diagnostic must not break the test job it observes.
decode_crash() {
    local serial="$1"
    if [[ -f "$ELF" ]] && command -v python3 >/dev/null 2>&1; then
        python3 scripts/decode-panic.py "$ELF" "$OUT_DIR" "$serial" || true
    fi
}

# These callbacks do not retry a failed operation. Once one fails the
# required success marker cannot qualify this ping; retain the complete cause.
check_message_failure() {
    local serial="$1" line
    line=$(grep -n -m1 -E 'Failed to send reaction:|Failed to send pong:|Failed to edit message ' "$serial" | cut -d: -f1) || true
    [[ -n "$line" ]] || return 0
    log "firmware reported a required messaging failure: $serial"
    sed -n "${line},$((line + 4))p" "$serial"
    return 1
}

check_crashes() {
    local serial
    for serial in "${QEMU_SERIAL_LOGS[@]:-}"; do
        [[ -n "$serial" ]] || continue
        if grep -q -E "$CRASH_RE" "$serial"; then
            log "firmware crashed during messaging: $serial"
            crash_context "$serial"
            decode_crash "$serial"
            return 1
        fi
        check_message_failure "$serial" || return 1
    done
}

# Print the serial lines around the first connection or allocation failure.
connection_context() {
    local serial="$1" line from
    line=$(grep -n -m1 -E 'failed:|Failed to connect:|TLS connect failed:|WS send error:|Dynamic Impl:.*failed|memory allocation of' "$serial" | cut -d: -f1) || true
    [[ -n "$line" ]] || return 0
    from=$(( line > 10 ? line - 10 : 1 ))
    log "--- first connection failure, serial lines $from-$((line + 5)) ---"
    sed -n "${from},$((line + 5))p" "$serial"
}

# wait_markers PID LOG MARKER...: each marker must show up in the serial log, in
# order, before the deadline; a crash signature or a QEMU exit fails at once.
wait_markers() {
    local pid="$1" serial="$2"
    shift 2
    local deadline=$((SECONDS + TEST_TIMEOUT)) marker
    for marker in "$@"; do
        until grep -q -F "$marker" "$serial"; do
            if ! kill -0 "$pid" 2>/dev/null; then
                log "QEMU exited before '$marker'"; tail -n 60 "$serial"; return 1
            fi
            if grep -q -E "$CRASH_RE" "$serial"; then
                log "firmware crashed before '$marker'"; crash_context "$serial"; decode_crash "$serial"; return 1
            fi
            check_message_failure "$serial" || return 1
            if (( SECONDS >= deadline )); then
                log "timed out waiting for '$marker'"; connection_context "$serial"; tail -n 60 "$serial"; return 1
            fi
            sleep 1
        done
        log "ok: $marker"
    done
}

admin_curl() {
    local auth_header=()
    if [[ -n "${ADMIN_TOKEN:-}" ]]; then
        auth_header=(-H "X-Admin-Token: $ADMIN_TOKEN")
    fi
    curl -sS "${auth_header[@]}" "$@"
}

admin_get() { admin_curl --max-time 10 "http://127.0.0.1:$1$2"; }

# json_field JSON EXPR: evaluate a python expression over the parsed document.
json_field() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2" <<<"$1"; }

# The pn `/device` reports is the device's own JID (user:device@server); a
# message is addressed to the account, so the device part comes off.
account_jid() { sed -E 's/[:.][0-9]+@/@/' <<<"$1"; }

# wait_for_message PORT SUBSTRING [ID]: poll for matching inbound text,
# optionally requiring the exact sent ID to exclude replayed earlier messages.
wait_for_message() {
    local port="$1" needle="$2" deadline=$((SECONDS + MESSAGE_TIMEOUT)) messages id_literal
    id_literal="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "${3:-}")"
    until messages="$(admin_get "$port" /messages)" \
        && [[ "$(json_field "$messages" "any(not m['from_me'] and $needle in (m['text'] or '') and (not $id_literal or m['id'] == $id_literal) for m in d['messages'])")" == True ]]; do
        check_crashes || return 1
        if (( SECONDS >= deadline )); then
            log "no message containing $needle on port $port; /messages -> $messages"
            return 1
        fi
        sleep 1
    done
    log "ok: message containing $needle arrived on port $port"
}

# The markers a boot logs on its way to a live session, in order. Each one is a
# real stage of the stack on the emulated chip: boot, DHCP over the emulated NIC,
# the Noise handshake against the mock server, then the session.
BOOT_MARKERS=("whatsapp-esp32 starting" "Ethernet connected! IP:" "Bot built, starting run loop")

# Floors for the worker-stack high-water marks in GET /metrics, in bytes.
# Override per run (WA_MAIN_MIN=...). These are regression gates, not tuning
# targets: on the C3 the tightest stack runs with only hundreds of bytes of
# headroom, so a change that silently eats stack must break the suite loudly
# instead of shipping an OOM to a board nobody boots here.
WA_MAIN_MIN="${WA_MAIN_MIN:-2048}"
WA_BLOCKING_MIN="${WA_BLOCKING_MIN:-512}"
WS_TRANSPORT_MIN="${WS_TRANSPORT_MIN:-512}"
WA_NVS_MIN="${WA_NVS_MIN:-512}"

# metric_floor METRICS FIELD FLOOR: the high-water mark FIELD in the /metrics
# document must be at least FLOOR bytes still free, or the run fails.
metric_floor() {
    local metrics="$1" field="$2" floor="$3" value
    if ! value="$(json_field "$metrics" "int(d.get('$field') or 0)")"; then
        log "/metrics did not parse as JSON: $metrics"
        return 1
    fi
    if (( value < floor )); then
        log "stack floor violated: $field=$value < $floor"
        return 1
    fi
    log "ok: $field=$value >= $floor"
}

# metrics_gate PORT NAME: fetch /metrics from a board and check every stack
# floor. Runs after the messaging stage so the marks cover pairing, reboot
# and a full ping/pong round trip.
metrics_gate() {
    local port="$1" name="$2" metrics device
    if ! metrics="$(admin_get "$port" /metrics)"; then
        log "GET /metrics failed on board $name: $metrics"
        return 1
    fi
    echo "$metrics" | tee "$OUT_DIR/qemu-metrics-$name.json" >&2
    device="$(admin_get "$port" /device)" || return 1
    if [[ "$(json_field "$device" "d.get('connected') is True")" != True ]]; then
        log "board $name is disconnected after its encrypted roundtrip"
        return 1
    fi
    if [[ "$(json_field "$metrics" "d['reset_reason'] == 'PowerOn' and d['last_panic'] is None and d['coredump'] is None")" != True ]]; then
        log "board $name reset unexpectedly or retained a panic/coredump"
        return 1
    fi
    metric_floor "$metrics" stack_wa_main_min "$WA_MAIN_MIN" || return 1
    metric_floor "$metrics" stack_wa_blocking_min "$WA_BLOCKING_MIN" || return 1
    metric_floor "$metrics" stack_ws_transport_min "$WS_TRANSPORT_MIN" || return 1
    metric_floor "$metrics" stack_wa_nvs_min "$WA_NVS_MIN" || return 1
}

# Preserve failures and publish serial context even when a synchronous admin
# request times out before the next crash/connection check can run.
cmd_test_exit() {
    local status=$? pid serial
    stop_all || true
    for pid in "${QEMU_PIDS[@]:-}"; do
        [[ -n "$pid" ]] && wait "$pid" 2>/dev/null || true
    done
    if (( status != 0 )); then
        for serial in "${QEMU_SERIAL_LOGS[@]:-}"; do
            [[ -f "$serial" ]] || continue
            log "--- failure context: $serial ---"
            if grep -q -E "$CRASH_RE" "$serial"; then
                crash_context "$serial" || true
            fi
            connection_context "$serial" || true
            tail -n 80 "$serial" >&2 || true
        done
    fi
    return "$status"
}

cmd_test() {
    trap cmd_test_exit EXIT
    local port_a port_b
    port_a="$(board_port a)"
    port_b="$(board_port b)"

    # QEMU writes the emulated flash back into the image file, which is what the
    # reboot stage relies on. It also means a previous run left board a paired,
    # so both images are rebuilt here: stage 1 asserts an empty store.
    log "rebuilding both flash images so the run starts from an unpaired store"
    cmd_image a
    cmd_image b

    # 1. First boot of board a: fresh store, QR pairing against the mock server.
    boot a "$port_a" "$OUT_DIR/qemu-a-boot1.log"
    local pid_a=$BOOT_PID device
    wait_markers "$pid_a" "$OUT_DIR/qemu-a-boot1.log" "${BOOT_MARKERS[@]}" \
        "WhatsApp NVS loaded: device=false" "QR CODE" "Connected to WhatsApp!"
    # Guarded like the /send call below: an unguarded assignment under
    # `set -e` would abort on a transient curl failure with no diagnostic.
    if ! device="$(admin_get "$port_a" /device)"; then
        log "board a, boot 1: GET /device failed: $device"
        return 1
    fi
    log "board a, boot 1: GET /device -> $device"
    [[ "$(json_field "$device" "d['connected']")" == True ]] || { log "board a is not connected"; return 1; }
    local pn_a
    if ! pn_a="$(json_field "$device" "d['pn'] or ''")"; then
        log "board a, boot 1: /device was not JSON: $device"
        return 1
    fi
    if [[ -z "$pn_a" ]]; then
        log "board a connected without reporting a number; /device -> $device"
        return 1
    fi

    # 2. Reboot board a from the same flash image. The credentials and Signal
    #    state must come back from the wa_store partition: no QR this time, the
    #    same number, and a live session.
    log "stopping board a and booting it again from the same image"
    stop "$pid_a"
    boot a "$port_a" "$OUT_DIR/qemu-a-boot2.log"
    pid_a=$BOOT_PID
    wait_markers "$pid_a" "$OUT_DIR/qemu-a-boot2.log" "${BOOT_MARKERS[@]}" \
        "WhatsApp NVS loaded: device=true" "Connected to WhatsApp!"
    if grep -q -F "QR CODE" "$OUT_DIR/qemu-a-boot2.log"; then
        log "board a asked for a QR scan after the reboot: the stored credentials were not used"
        return 1
    fi
    if ! device="$(admin_get "$port_a" /device)"; then
        log "board a, boot 2: GET /device failed: $device"
        return 1
    fi
    log "board a, boot 2: GET /device -> $device"
    [[ "$(json_field "$device" "d['connected'] and d['pn'] == '$pn_a'")" == True ]] \
        || { log "board a did not come back as the same connected device"; return 1; }

    # 3. A second board, which the mock server pairs as its own number.
    #    Board a pings it; b's bot answers with a reaction, a quoted
    #    reply and an edit; both sides must see the other's message land.
    boot b "$port_b" "$OUT_DIR/qemu-b-boot1.log"
    local pid_b=$BOOT_PID
    wait_markers "$pid_b" "$OUT_DIR/qemu-b-boot1.log" "${BOOT_MARKERS[@]}" "Connected to WhatsApp!"
    if ! device="$(admin_get "$port_b" /device)"; then
        log "board b: GET /device failed: $device"
        return 1
    fi
    log "board b: GET /device -> $device"
    local to_b sent pn_b sent_id
    if ! pn_b="$(json_field "$device" "d['pn'] or ''")"; then
        log "board b: /device was not JSON: $device"
        return 1
    fi
    to_b="$(account_jid "$pn_b")"
    if [[ -z "$to_b" ]]; then
        log "board b connected without reporting a number; /device -> $device"
        return 1
    fi
    log "board a -> board b ($to_b): ping"
    if ! sent="$(admin_curl --max-time 60 -H 'Content-Type: application/json' \
        -d "{\"to\":\"$to_b\",\"text\":\"\\ud83e\\udd80ping\"}" "http://127.0.0.1:$port_a/send")"; then
        log "curl failed: $sent"
        return 1
    fi
    log "POST /send -> $sent"
    [[ "$(json_field "$sent" "d.get('result') == 'sent'")" == True ]] || { log "send failed"; return 1; }
    sent_id="$(json_field "$sent" "d['message_id']")"
    [[ -n "$sent_id" ]] || return 1
    wait_for_message "$port_b" "'\U0001f980ping'" "$sent_id"
    wait_markers "$pid_b" "$OUT_DIR/qemu-b-boot1.log" "Reaction sent" "Send took" "Edit sent for message"
    wait_for_message "$port_a" "'Pong!'"
    wait_markers "$pid_a" "$OUT_DIR/qemu-a-boot2.log" "Quoted message reference: $sent_id"

    metrics_gate "$port_a" a-before-session-reboot || return 1
    metrics_gate "$port_b" b-before-session-reboot || return 1

    # Both Signal sessions now exist. Reboot both peers, not only the device
    # that paired before the first message: the next exchange must decrypt
    # persisted sessions and handle the sender counter's reserved range.
    stop "$pid_a"
    stop "$pid_b"
    boot a "$port_a" "$OUT_DIR/qemu-a-boot3.log"
    pid_a=$BOOT_PID
    boot b "$port_b" "$OUT_DIR/qemu-b-boot2.log"
    pid_b=$BOOT_PID
    wait_markers "$pid_a" "$OUT_DIR/qemu-a-boot3.log" "${BOOT_MARKERS[@]}" \
        "WhatsApp NVS loaded: device=true" "Connected to WhatsApp!"
    wait_markers "$pid_b" "$OUT_DIR/qemu-b-boot2.log" "${BOOT_MARKERS[@]}" \
        "WhatsApp NVS loaded: device=true" "Connected to WhatsApp!"
    if grep -q -F "QR CODE" "$OUT_DIR/qemu-a-boot3.log" "$OUT_DIR/qemu-b-boot2.log"; then
        log "a peer requested QR pairing after persisting its Signal session"
        return 1
    fi
    device="$(admin_get "$port_a" /device)" || return 1
    [[ "$(json_field "$device" "d['connected'] and d['pn'] == '$pn_a'")" == True ]] || return 1
    device="$(admin_get "$port_b" /device)" || return 1
    [[ "$(json_field "$device" "d['connected'] and d['pn'] == '$pn_b'")" == True ]] || return 1
    # These are fresh processes: /messages cannot satisfy the assertions with
    # the previous ping/pong. The bot's Pong is a quoted encrypted reply.
    log "reloaded Signal sessions: repeating encrypted ping/quoted pong"
    sent="$(admin_curl --max-time 60 -H 'Content-Type: application/json' \
        -d "{\"to\":\"$to_b\",\"text\":\"\\ud83e\\udd80ping\"}" "http://127.0.0.1:$port_a/send")" || return 1
    log "POST /send after session reboot -> $sent"
    [[ "$(json_field "$sent" "d.get('result') == 'sent'")" == True ]] || {
        check_crashes || return 1
        connection_context "$OUT_DIR/qemu-a-boot3.log"
        return 1
    }
    sent_id="$(json_field "$sent" "d['message_id']")"
    [[ -n "$sent_id" ]] || return 1
    wait_for_message "$port_b" "'\U0001f980ping'" "$sent_id"
    wait_markers "$pid_b" "$OUT_DIR/qemu-b-boot2.log" "Reaction sent" "Send took" "Edit sent for message"
    wait_for_message "$port_a" "'Pong!'"
    wait_markers "$pid_a" "$OUT_DIR/qemu-a-boot3.log" "Quoted message reference: $sent_id"

    # Gate both peaks after the reloaded-session roundtrip as well.
    metrics_gate "$port_a" a || return 1
    metrics_gate "$port_b" b || return 1
    check_crashes || return 1
    echo >&2
    log "PASS"
}

case "${1:-}" in
    build) cmd_build ;;
    rebuild) cmd_rebuild ;;
    image) cmd_image "${2:-a}" ;;
    run) cmd_run "${2:-a}" ;;
    test) cmd_test ;;
    all) cmd_build; cmd_test ;;
    *) sed -n '2,25p' "$0"; exit 2 ;;
esac
