#!/usr/bin/env bash
# beats-battery.sh — read Beats earbud battery levels on Linux.
#
# Re-implements the "B2P" protocol used by the official Beats Android app
# (com.apple.beats.adapters.B2pAdapter / libB2pAdapter.so) for products with
# protocol_id 4 — Powerbeats Pro, Powerbeats Pro 2, Beats Fit Pro, Studio Buds, ...
#
# Transport : RFCOMM, SPP service UUID 00001101-0000-1000-8000-00805f9b34fb
# Frame     : FF B2 <len:u16le> <seq:u8> <opcode:u16le> [status:u8 (responses)] <payload> <crc32:u32le>
#             len = whole frame incl. CRC; CRC-32 poly 0x04C11DB7, MSB-first, init 0, final ~
# Query     : B2P_CMD_PING (0x4000, payload 00 02), then CASE_INFO_GET (0x4430)
#             -> response 0x4431 with a 20-byte "BeatsInfo" record (3 x 5-byte battery slots + case state)
#
# A fallback (--ble) passively decodes Apple "Proximity Pairing" BLE adverts the same way the app does.
#
# Requirements: bash, python3 (stdlib only), bluez (bluetoothctl; sdptool optional). No root needed.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: beats-battery.sh [options] [MAC]

  MAC               Bluetooth address of the buds (default: first connected Beats device)
  -c, --channel N   RFCOMM channel (default: SDP lookup of SPP, then probe 1-30)
  -j, --json        JSON output
  -s, --short       one-line output, e.g. "L 80% R 75%+ C 40%"   (+ = charging)
  -w, --watch SEC   keep the link open, re-query every SEC seconds, print live notifications
  -b, --ble [SEC]   don't connect; decode BLE advertisements for SEC seconds (default 8)
      --mediatek    force MediaTek enum tables (auto-detected from the product ID otherwise)
  -d, --debug       hex-dump every frame sent/received
  -h, --help        this help
EOF
}

MAC="" CHANNEL="" FORMAT="text" WATCH=0 BLE=0 BLE_SECS=8 MEDIATEK="auto" DEBUG=0
while (($#)); do
  case "$1" in
    -c|--channel) CHANNEL="$2"; shift 2 ;;
    -j|--json)    FORMAT="json"; shift ;;
    -s|--short)   FORMAT="short"; shift ;;
    -w|--watch)   WATCH="$2"; shift 2 ;;
    -b|--ble)     BLE=1; shift; if [[ "${1:-}" =~ ^[0-9]+$ ]]; then BLE_SECS="$1"; shift; fi ;;
    --mediatek)   MEDIATEK="yes"; shift ;;
    -d|--debug)   DEBUG=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    -*)           echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)            MAC="${1^^}"; shift ;;
  esac
done

command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }

# ---------- device discovery (BlueZ) ----------------------------------------
modalias_pid() {  # "bluetooth:v004Cp200Bd0110" -> 200B
  timeout 5 bluetoothctl info "$1" 2>/dev/null | sed -n 's/.*Modalias: *bluetooth:v004Cp\([0-9A-Fa-f]\{4\}\).*/\1/p' | head -1
}

find_connected_beats() {
  local addr name
  # "devices Connected" exists on BlueZ >= 5.65; fall back to checking each paired device
  while read -r _ addr name; do
    [[ -z "$addr" ]] && continue
    if timeout 5 bluetoothctl info "$addr" 2>/dev/null | grep -q "Connected: yes"; then
      if [[ -n "$(modalias_pid "$addr")" || "$name" =~ [Bb]eats ]]; then echo "$addr"; return 0; fi
    fi
  done < <(timeout 5 bluetoothctl devices Connected 2>/dev/null || timeout 5 bluetoothctl devices 2>/dev/null)
  return 1
}

PID=""
if ((BLE == 0)); then
  if [[ -z "$MAC" && -z "${BEATS_TRANSPORT:-}" ]]; then
    MAC="$(find_connected_beats)" || { echo "No connected Beats device found. Connect the buds, or pass the MAC." >&2; exit 1; }
  fi
  [[ -n "$MAC" ]] && PID="$(modalias_pid "$MAC" || true)"

  # SPP channel via SDP (what Android's createInsecureRfcommSocketToServiceRecord(0x1101) resolves)
  if [[ -z "$CHANNEL" && -n "$MAC" ]] && command -v sdptool >/dev/null; then
    CHANNEL="$(timeout 10 sdptool search --bdaddr "$MAC" SP 2>/dev/null | sed -n 's/.*Channel: *\([0-9]\+\).*/\1/p' | head -1 || true)"
  fi
fi

export MAC CHANNEL FORMAT WATCH BLE BLE_SECS MEDIATEK DEBUG PID

if ((BLE)) && [[ -z "${BLUEZ_OBJECTS:-}" ]]; then
  # BlueZ only keeps fresh ManufacturerData while discovery is running.
  timeout "$((BLE_SECS + 2))" bluetoothctl --timeout "$BLE_SECS" scan on >/dev/null 2>&1 || true
  BLUEZ_OBJECTS="$(busctl --system --json=short call org.bluez / org.freedesktop.DBus.ObjectManager GetManagedObjects 2>/dev/null || true)"
  export BLUEZ_OBJECTS
fi

exec python3 -I - <<'PYEOF'
import os, sys, json, socket, struct, time, select

ENV = os.environ
FORMAT, DEBUG = ENV["FORMAT"], ENV["DEBUG"] == "1"

PRODUCTS = {  # B2P (protocol_id 4) products, assets/products_offline.json
    0x200B: "Powerbeats Pro", 0x200D: "Powerbeats", 0x200C: "Beats Solo Pro",
    0x2011: "Beats Studio Buds", 0x2012: "Beats Fit Pro", 0x2016: "Beats Studio Buds +",
    0x2017: "Beats Studio Pro", 0x2025: "Beats Solo 4", 0x2026: "Beats Solo Buds",
    0x201A: "Beats Pill", 0x201D: "Powerbeats Pro 2", 0x202F: "Powerbeats Fit", 0x2038: "Beats 360",
}
# products whose descriptor carries the "Mediatek" feature
MEDIATEK_PIDS = {0x2038, 0x201A, 0x2026, 0x2025, 0x2017, 0x2016, 0x2011}

pid = int(ENV["PID"], 16) if ENV.get("PID") else None
mediatek = ENV["MEDIATEK"] == "yes" or (ENV["MEDIATEK"] == "auto" and pid in MEDIATEK_PIDS)
model = PRODUCTS.get(pid, "Beats device") if pid else "Beats device"

def die(msg, code=1):
    print(msg, file=sys.stderr); sys.exit(code)

def hexs(b): return " ".join(f"{x:02X}" for x in b)

# ---------- B2P link layer (libB2pAdapter.so: b2p_link_*) -------------------
CRC_TAB = []
for i in range(256):
    c = i << 24
    for _ in range(8):
        c = ((c << 1) ^ 0x04C11DB7) if c & 0x80000000 else (c << 1)
    CRC_TAB.append(c & 0xFFFFFFFF)

def crc32(data):  # b2p_crc32_calc + b2p_crc32_calc_done
    c = 0
    for b in data:
        c = (CRC_TAB[(c >> 24) ^ b] ^ (c << 8)) & 0xFFFFFFFF
    return ~c & 0xFFFFFFFF

def frame(seq, opcode, body):
    hdr = struct.pack("<BBHBH", 0xFF, 0xB2, len(body) + 11, seq, opcode)
    pkt = hdr + body
    return pkt + struct.pack("<I", crc32(pkt))

class B2P:
    OP_PING, OP_CASE_INFO_GET, OP_BATT_NOTIFY = 0x4000, 0x4430, 0x4162

    def __init__(self, sock):
        self.s, self.buf, self.seq, self.on_notify = sock, b"", 0, None

    def _send(self, pkt):
        if DEBUG: print("TX", hexs(pkt), file=sys.stderr)
        self.s.sendall(pkt)

    def _next_seq(self):  # seqno wraps 0xFF -> 1 like b2p_link_send_or_queue_packet
        self.seq = 1 if self.seq in (0, 0xFF) else self.seq + 1
        return self.seq

    def _read_frame(self, deadline):
        while True:
            i = self.buf.find(b"\xFF\xB2")
            if i < 0:
                self.buf = self.buf[-1:]
            else:
                self.buf = self.buf[i:]
                if len(self.buf) >= 4:
                    ln = struct.unpack_from("<H", self.buf, 2)[0]
                    if ln < 9 or ln > 4096:
                        self.buf = self.buf[2:]; continue
                    if len(self.buf) >= ln:
                        pkt, self.buf = self.buf[:ln], self.buf[ln:]
                        if DEBUG: print("RX", hexs(pkt), file=sys.stderr)
                        if crc32(pkt[:-4]) != struct.unpack_from("<I", pkt, ln - 4)[0]:
                            if DEBUG: print("   bad CRC, dropped", file=sys.stderr)
                            continue
                        return pkt[4], struct.unpack_from("<H", pkt, 5)[0], pkt[7:-4]
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.s], [], [], left)[0]:
                return None
            chunk = self.s.recv(4096)
            if not chunk:
                raise ConnectionError("link closed by device")
            self.buf += chunk

    def _handle_command(self, seq, op, data):
        # Device-initiated command: the app always ACKs with opcode|1, same seq, status 0, no payload.
        self._send(frame(seq, op | 1, b"\x00"))
        if op & 0xFFF == self.OP_BATT_NOTIFY & 0xFFF and len(data) >= 5 and self.on_notify:
            self.on_notify(data)

    def pump(self, timeout):
        deadline = time.monotonic() + timeout
        while (f := self._read_frame(deadline)) is not None:
            seq, op, rest = f
            if not op & 1: self._handle_command(seq, op, rest)

    def request(self, opcode, payload=b"", timeout=3.0, retries=2):
        # request_with_retry(): 3 s timeout, up to 2 retries 100 ms apart
        for _ in range(retries + 1):
            seq = self._next_seq()
            self._send(frame(seq, opcode, payload))
            deadline = time.monotonic() + timeout
            while (f := self._read_frame(deadline)) is not None:
                rseq, op, rest = f
                if not op & 1:
                    self._handle_command(rseq, op, rest); continue
                if op == opcode | 1 and rseq == seq:
                    return rest[0], rest[1:]  # status, payload
            time.sleep(0.1)
        return None

# ---------- record decoders (Java: jw, bw, ew/iw/gw/hw/fw/dw) ---------------
SLOT_ID = {1: "single", 2: "right", 4: "left", 8: "case"}
STATE = {0: "charged", 1: "charging", 2: "discharging"}
HEALTH = {1: "good", 2: "warning", 3: "critical"}
LID = ({0: "closed", 1: "open"} if mediatek else {1: "closed", 2: "open"})
DOCK = ({1: "docked", 2: "docked (dead)", 3: "undocked"} if mediatek
        else {1: "undocked", 2: "docked", 3: "docked (dead)"})

def decode_slot(b):
    lvl = b[2] if b[2] <= 100 else 0  # jw: (b < 0 || b > 100) ? 0 : b
    state = STATE.get(b[3], "unknown")
    if b[3] == 0 and lvl < 100:  # native b2pGetBattery only treats state 0 as "on power" at 100%
        state = "not charging"
    return {"id": SLOT_ID.get(b[0], "unknown"), "level": lvl,
            "state": state, "health": HEALTH.get(b[4], "unknown"),
            "removable": b[1] == 1}

def decode_info(p):  # 20 bytes, B2P_RSP_CASE_INFO_GET
    slots = [decode_slot(p[i:i + 5]) for i in (0, 5, 10)]
    return {"batteries": {s["id"]: s for s in slots if s["id"] != "unknown"},
            "lid": LID.get(p[15], "unknown"), "led_state": p[16], "led_color": p[17],
            "left_bud": DOCK.get(p[18], "unknown"), "right_bud": DOCK.get(p[19], "unknown")}

def decode_single(p):  # 5 bytes, B2P_RSP_BATT_INFO_GET / BATT_INFO_NOTIFY (b2pGetBattery)
    s = decode_slot(p)
    s["id"] = "single" if s["id"] == "unknown" else s["id"]
    return {"batteries": {s["id"]: s}}

# ---------- output ----------------------------------------------------------
ORDER = ("left", "right", "case", "single")

def emit(info, source, addr):
    bats = info["batteries"]
    if FORMAT == "json":
        print(json.dumps({"device": model, "address": addr, "product_id": pid, "source": source, **info}), flush=True)
        return
    if FORMAT == "short":
        parts = []
        for k in ORDER:
            if k in bats:
                b = bats[k]; mark = "+" if b["state"] == "charging" else ""
                parts.append(f"{k[0].upper()} {b['level']}%{mark}" if b["level"] is not None else f"{k[0].upper()} ?")
        print(" ".join(parts) or "no data", flush=True)
        return
    print(f"{model}" + (f" ({addr})" if addr else "") + f" via {source}")
    for k in ORDER:
        if k in bats:
            b = bats[k]
            lvl = f"{b['level']:3d}%" if b["level"] is not None else "  ?"
            extra = "" if b.get("health") in (None, "good", "unknown") else f", battery {b['health']}"
            print(f"  {k.capitalize():<6} {lvl}  ({b['state']}{extra})")
    if "lid" in info:
        print(f"  Case lid: {info['lid']}   left bud: {info['left_bud']}   right bud: {info['right_bud']}")
    sys.stdout.flush()

# ---------- RFCOMM mode ---------------------------
def open_link():
    t = ENV.get("BEATS_TRANSPORT", "")
    mac = ENV["MAC"]
    chans = [int(ENV["CHANNEL"])] if ENV.get("CHANNEL") else list(range(1, 31))
    last = None
    for ch in chans:
        s = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_STREAM, socket.BTPROTO_RFCOMM)
        s.settimeout(8)
        try:
            s.connect((mac, ch))
        except OSError as e:
            last = e; s.close(); continue
        if len(chans) == 1: return s
        # probing: confirm this channel speaks B2P before accepting it
        if B2P(s).request(B2P.OP_PING, b"\x00\x02", timeout=1.5, retries=0) is not None:
            os.environ["CHANNEL"] = str(ch); return s
        s.close()
    die(f"Could not open a B2P RFCOMM channel on {mac}: {last or 'no channel answered PING'}\n"
        "Make sure the buds are connected (and out of the case), or try --ble.")

def query(link):
    r = link.request(B2P.OP_CASE_INFO_GET)
    if r is None: return None, "timeout"
    status, p = r
    if status != 0: return None, f"status {status}"
    if len(p) == 20: return decode_info(p), None
    if len(p) == 5:  return decode_single(p), None
    return None, f"unexpected payload length {len(p)}"

def rfcomm_main():
    s = open_link()
    s.setblocking(True)
    link = B2P(s)
    addr = ENV.get("MAC") or None
    link.request(B2P.OP_PING, b"\x00\x02", timeout=2, retries=1)  # b2pConfirmConnection
    info, err = query(link)
    if info is None: die(f"B2P CASE_INFO_GET failed: {err}")
    emit(info, "B2P/RFCOMM", addr)
    interval = float(ENV["WATCH"])
    if interval <= 0: return
    link.on_notify = lambda p: emit(decode_single(p), "B2P notify", addr)
    try:
        while True:
            link.pump(interval)
            info, err = query(link)
            if info: emit(info, "B2P/RFCOMM", addr)
            elif DEBUG: print("query failed:", err, file=sys.stderr)
    except KeyboardInterrupt:
        pass

# ---------- BLE advertisement mode (Java: dq.handleMessage + wp.a/wp.b) ------
def ble_batteries(m, untethered):
    """m = Apple manufacturer data with the 0x004C company id stripped (as Android/BlueZ give it)."""
    if len(m) < 17 or m[0] != 0x07: return None
    pid_ = m[3] | m[4] << 8
    if pid_ not in PRODUCTS: return None
    sub = m[2]
    if sub == 7:            flip, li, ri, ci, nib = 5, 6, 7, 8, False      # unpaired / pairing mode
    elif sub != 0:          flip, li, ri, ci, nib = 7, 6, 6, 7, True       # paired / proximity
    else:                   flip, li, ri, ci, nib = 11, 12, 13, 14, False
    if nib:
        lv, rv, cv = (m[li] & 15) * 10, (m[ri] >> 4) * 10, (m[ci] & 15) * 10
        lc = rc = cc = None
    else:
        lv, rv, cv = m[li] & 0x7F, m[ri] & 0x7F, m[ci] & 0x7F
        lc, rc, cc = bool(m[li] & 0x80), bool(m[ri] & 0x80), bool(m[ci] & 0x80)
    if (m[flip] & 31) <= 0:
        lv, rv, lc, rc = rv, lv, rc, lc
    out = {}
    for k, v, c in (("left", lv, lc), ("case", cv, cc), ("right", rv, rc)):
        if 0 <= v <= 100:
            out[k] = {"id": k, "level": v, "state": "unknown" if c is None else ("charging" if c else "discharging")}
    if len(out) == 1 or not untethered:
        v = next(iter(out.values()), None)
        out = {"single": {**v, "id": "single"}} if v else {}
    return pid_, out

def ble_main():
    global pid, model
    raw = ENV.get("BLUEZ_OBJECTS", "")
    if not raw: die("Could not read BlueZ objects over D-Bus (is bluetoothd running?)")
    objs = json.loads(raw)["data"][0]
    want = ENV.get("MAC", "").upper()
    found = 0
    for path, ifaces in objs.items():
        dev = ifaces.get("org.bluez.Device1")
        if not dev: continue
        addr = dev.get("Address", {}).get("data", "")
        if want and addr.upper() != want: continue
        md = dev.get("ManufacturerData", {}).get("data", {})
        apple = md.get("76") or md.get(76)
        if not apple: continue
        r = ble_batteries(bytes(apple["data"]), untethered=True)
        if not r or not r[1]: continue
        pid, model = r[0], PRODUCTS[r[0]]
        emit({"batteries": r[1]}, "BLE advert", addr)
        found += 1
    if not found:
        die("No Beats proximity advertisement seen. Open the case lid near the computer and retry.")

try:
    ble_main() if ENV["BLE"] == "1" else rfcomm_main()
except ConnectionError as e:
    die(str(e))
PYEOF
