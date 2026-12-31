#!/usr/bin/env bash
# ==============================================================================
# SHaring v1.0.0 — Full-Featured BitTorrent v1/v2/Hybrid Client in a Single .sh
# Core Dependencies: ONLY bash (>= 4.3, /dev/tcp, /dev/udp) + GNU coreutils
# Optional Enhancements (auto-detected, graceful fallback if absent):
#   - openssl: HTTPS trackers, HTTPS WebSeeds (BEP 19)
#   - socat:   Incoming TCP listener (--listen / passive seeding + MSE Responder),
#              DHT UDP responder, LSD (BEP 14), UPnP IGD, SOCKS5/HTTP proxy,
#              --interface (VPN kill-switch)
#               (dd, od, tr, sha1sum, sha256sum, nproc, mktemp, mkdir, rm, mv,
#                cat, stat, truncate, timeout, date, sleep, wc, cut, sort, uniq)
#
# Supported protocols & features:
#   - BEP 3:  BitTorrent v1 Protocol (Bencode, Peer Wire, SHA-1 Verification)
#   - BEP 5:  DHT Kademlia Client (over bash /dev/udp, iterative get_peers)
#   - BEP 6:  Fast Extension (HAVE_ALL, HAVE_NONE, SUGGEST, REJECT, ALLOWED_FAST)
#   - BEP 9:  Magnet Links & ut_metadata (btih hex/base32 & btmh v2)
#   - BEP 10: Extension Protocol (ext handshake, dynamic message IDs)
#   - BEP 11: Peer Exchange (ut_pex bidirectional peer sharing)
#   - BEP 12: Multitracker Metadata Extension (announce-list)
#   - BEP 15: UDP Tracker Protocol (over bash /dev/udp)
#   - BEP 16: Super-Seeding (--super-seed)
#   - BEP 19: HTTP WebSeeds (url-list & magnet ws= over /dev/tcp Range GET)
#   - BEP 23: Tracker Compact Peer Lists (+ dict peers)
#   - BEP 47: Padding Files (virtual .pad files for hybrid torrents)
#   - BEP 52: BitTorrent v2 & Hybrid v1+v2 (SHA-256 Merkle Trees, file tree,
#             piece layers, HASH_REQUEST/HASHES/HASH_REJECT, --create --v2/--hybrid)
#   - MSE/PE: BitTorrent Message Stream Encryption (Pure-Bash 768-bit
#             Montgomery Diffie-Hellman + RC4 stream cipher, header & full RC4)
#   - Smart Engine: Auto-multithreading (nproc), Rarest-First piece selection,
#             Endgame Mode with CANCEL, Selective File Download (--select),
#             Rate Limiting (--max-dl / --max-ul), Tit-for-Tat / Choke control
# ==============================================================================

set -u
ORIG_LOCALE="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
export LC_ALL=C

readonly VERSION="1.0.0"
readonly CLIENT_PREFIX="-SH1000-"
readonly BLOCK_SIZE=16384
readonly PIPELINE_DEPTH=32
readonly CHUNK_BLOCKS=16  # 256 KiB block-chunk per atomic claim (16 peers share a 4 MiB piece!)
readonly CONNECT_TIMEOUT=6
readonly READ_TIMEOUT=15
readonly KEEPALIVE_INTERVAL=60
readonly STALE_LOCK_SEC=90

# Extension IDs we advertise in BEP 10 handshake
readonly OUR_EXT_METADATA=1
readonly OUR_EXT_PEX=2

# Auto-detect CPU threads via coreutils nproc
THREADS=$(nproc 2>/dev/null || echo 4)
(( THREADS < 1 )) && THREADS=1

# Auto-detect optional tools (graceful fallback to pure bash + coreutils)
HAS_SOCAT=0;   command -v socat   >/dev/null 2>&1 && HAS_SOCAT=1
HAS_OPENSSL=0; command -v openssl >/dev/null 2>&1 && HAS_OPENSSL=1

# Default configuration (auto-scaled for 100+ Mbit/s wide pipes)
OUT_DIR="."
MAX_PEERS=$(( THREADS * 2 > 48 ? 48 : (THREADS * 2 < 16 ? 16 : THREADS * 2) ))
LISTEN_PORT=6881
LISTEN_ENABLED=$HAS_SOCAT
ENABLE_LSD=0
ENABLE_UPNP=$HAS_SOCAT
ENABLE_NATPMP=1
ENABLE_UTP=0
UTP_ONLY=0
ENABLE_RESUME=1
BAN_THRESHOLD=3
IPFILTER_FILE=""
PROXY_URL=""       # socks5://host:port | http://host:port
BIND_IFACE=""      # e.g. wg0, tun0
SEQUENTIAL=0
SEED_AFTER=1
SEED_RATIO_MILLE=0  # e.g. 2000 = 2.0 ratio (0 = unlimited)
SEED_TIME_SEC=0     # e.g. 3600 = 60m seeding limit (0 = unlimited)
MAX_UPLOADS=4       # Tit-for-Tat upload slots (0 = unlimited)
SUPER_SEED=0
FIRST_LAST=0        # Prioritize first & last pieces of each file (video preview)
PRIORITY_SPEC=""    # e.g. "0:high,2:low,*.srt:high"
TEMP_DIR=""         # Incomplete download directory (moved to OUT_DIR on 100%)
ON_COMPLETE_CMD=""  # Shell command hook run on 100% completion
TLS_INSECURE=0      # 0 = verify TLS certs + SNI (default), 1 = allow self-signed (--insecure / -k)
SESSION_FILE=""     # Multi-torrent session state file for persistence/restore
ENABLE_DHT=1
ENABLE_PEX=1
QUIET=0
VERBOSE=0
TUI_MODE=0
TUI_ACTIVE=0
TUI_FD=2
TUI_TAB=1          # 1=Peers | 2=Files | 3=Logs
TUI_FILE_SCROLL=0
TUI_PAUSED=0
TUI_FORCE_ASCII=0
TUI_NO_COLOR=0
TUI_CMD_MSG=""
TUI_CMD_MSG_TS=0
declare -a TUI_CMD_HIST=()
# Terminal palette & glyph vars (initialized by tui_init_theme)
T_COLOR=256
T_ASCII=0
C_RST=""; C_BOLD=""; C_DIM=""; C_HDR=""; C_FTR=""; C_TAB=""; C_SEL=""
C_BOX=""; C_GRN=""; C_GRN_B=""; C_YEL=""; C_CYN=""; C_MAG=""; C_RED=""; C_WHT=""
G_TL="╭"; G_TR="╮"; G_BL="╰"; G_BR="╯"; G_H="─"; G_V="│"
G_BAR_F="━"; G_BAR_E="─"; G_MAP_H="█"; G_MAP_W="▓"; G_MAP_M="░"; G_MAP_S="·"
G_DL="▼"; G_UL="▲"; G_ST_DL="●"; G_ST_PA="❚❚"; G_ST_OK="✔"; G_INF="∞"
ENCRYPT_MODE="allow" # off | allow (default) | prefer | require | rc4
MAX_DL_KBS=0       # 0 = unlimited
MAX_UL_KBS=0       # 0 = unlimited
SELECT_FILTER=""   # comma-separated file indices or glob pattern
MODE="download"    # download | info | verify | create | scrape | _incoming | _incoming_mux | _dht_handle | _job
JOB_DIR=""
MAX_ACTIVE=3
WATCH_DIR=""
SESSION_DIR=""
PRE_READ_PEER_HS=""
declare -a TORRENT_INPUTS=()
INCOMING_WORKDIR=""
INCOMING_TORRENT=""
INCOMING_PEER_ID=""
INCOMING_CRYPTO="off"
MUX_SESSION_DIR=""
DHT_HANDLE_WORKDIR=""
DHT_HANDLE_NODE_ID=""
DHT_HANDLE_INFO_HASH=""
declare -a IPFILTER_STARTS=()
declare -a IPFILTER_ENDS=()
CREATE_VER="v1"    # v1 | v2 | hybrid
TORRENT_INPUT=""   # .torrent path or magnet:? URI
TORRENT_FILE=""
CREATE_SRC=""
CREATE_OUT=""
CREATE_PIECE_KB=256
declare -a CREATE_TRACKERS=()
declare -a MANUAL_PEERS=()
declare -a DHT_NODES=(
    "router.bittorrent.com:6881"
    "dht.transmissionbt.com:6881"
    "router.utorrent.com:6881"
)
CUSTOM_DHT_ONLY=0

# Runtime torrent state
WORKDIR=""
PEER_ID=""
PEER_ID_HEX=""
DHT_NODE_ID_HEX=""
TORRENT_VERSION="1" # 1 | 2 | hybrid
INFO_HASH_HEX=""    # 20-byte wire info_hash (v1 SHA-1 or truncated v2 SHA-256)
INFO_HASH_V1=""     # 20-byte SHA-1 (40 hex)
INFO_HASH_V2=""     # 32-byte SHA-256 (64 hex)
INFO_RAW_FILE=""    # path to raw bencoded info dict (for ut_metadata sharing)
INFO_RAW_SIZE=0
TORRENT_NAME=""
PIECE_LENGTH=0
TOTAL_LENGTH=0
REAL_TOTAL_LENGTH=0
REAL_NUM_FILES=0
NUM_PIECES=0
WANTED_PIECES=0
PIECES_HEX=""
declare -a PIECE_V2_HASH=()
declare -a PIECE_V2_LEN=()
declare -a PIECE_V2_OFFSET=()
TORRENT_COMMENT=""
TORRENT_CREATED_BY=""
TORRENT_CREATION_DATE=""
TORRENT_PRIVATE=0
declare -a TRACKERS=()
declare -a WEBSEEDS=()
declare -a FILE_PATHS=()
declare -a FILE_OFFSETS=()
declare -a FILE_LENGTHS=()
declare -a FILE_V2_ROOTS=()
declare -a FILE_IS_PAD=()
declare -a FILE_SELECTED=()
declare -a FILE_PRIORITY=() # 0=skip, 1=low, 2=normal, 3=high
NUM_FILES=0

# Precomputed session DH keypair for MSE/PE
DH_XA_HEX=""
DH_YA_HEX=""

# Bencode parser globals
BENC_HEX=""
BENC_LEN_HEX=0
BENC_POS=0
BENC_INFO_START=-1
BENC_INFO_END=-1
declare -A BENC_VAL=()
declare -A BENC_TYPE=()
declare -A BENC_COUNT=()
declare -A BENC_KEYS=()

# ==============================================================================
# Logging & Formatting Helpers
# ==============================================================================

log_info() {
    (( QUIET )) && return 0
    if (( TUI_ACTIVE )) && [[ -n "$WORKDIR" ]]; then
        printf '[%s] [INFO] %s\n' "$(date +%H:%M:%S)" "$*" >> "$WORKDIR/tui.log"
        return 0
    fi
    printf '\r\033[K\033[1;34m[INFO]\033[0m %s\n' "$*" >&2
}

log_ok() {
    (( QUIET )) && return 0
    if (( TUI_ACTIVE )) && [[ -n "$WORKDIR" ]]; then
        printf '[%s] [OK]   %s\n' "$(date +%H:%M:%S)" "$*" >> "$WORKDIR/tui.log"
        return 0
    fi
    printf '\r\033[K\033[1;32m[OK]\033[0m   %s\n' "$*" >&2
}

log_warn() {
    (( QUIET )) && return 0
    if (( TUI_ACTIVE )) && [[ -n "$WORKDIR" ]]; then
        printf '[%s] [WARN] %s\n' "$(date +%H:%M:%S)" "$*" >> "$WORKDIR/tui.log"
        return 0
    fi
    printf '\r\033[K\033[1;33m[WARN]\033[0m %s\n' "$*" >&2
}

log_err() {
    if (( TUI_ACTIVE )) && [[ -n "$WORKDIR" ]]; then
        printf '[%s] [ERR]  %s\n' "$(date +%H:%M:%S)" "$*" >> "$WORKDIR/tui.log"
        return 0
    fi
    printf '\r\033[K\033[1;31m[ERR]\033[0m  %s\n' "$*" >&2
}

log_dbg() {
    (( VERBOSE )) || return 0
    if (( TUI_ACTIVE )) && [[ -n "$WORKDIR" ]]; then
        printf '[%s] [DBG]  %s\n' "$(date +%H:%M:%S)" "$*" >> "$WORKDIR/tui.log"
        return 0
    fi
    printf '\r\033[K\033[0;90m[DBG]\033[0m  %s\n' "$*" >&2
}

format_bytes() {
    local b="${1:-0}"
    if (( b >= 1073741824 )); then
        local whole=$(( b / 1073741824 ))
        local frac=$(( (b % 1073741824) * 100 / 1073741824 ))
        printf '%d.%02d GiB' "$whole" "$frac"
    elif (( b >= 1048576 )); then
        local whole=$(( b / 1048576 ))
        local frac=$(( (b % 1048576) * 100 / 1048576 ))
        printf '%d.%02d MiB' "$whole" "$frac"
    elif (( b >= 1024 )); then
        local whole=$(( b / 1024 ))
        local frac=$(( (b % 1024) * 10 / 1024 ))
        printf '%d.%01d KiB' "$whole" "$frac"
    else
        printf '%d B' "$b"
    fi
}

format_eta() {
    local secs="${1:-0}"
    if (( secs < 0 || secs > 359999 )); then
        printf '%s' '--:--'
        return
    fi
    local h=$(( secs / 3600 ))
    local m=$(( (secs % 3600) / 60 ))
    local s=$(( secs % 60 ))
    if (( h > 0 )); then
        printf '%dh%02dm%02ds' "$h" "$m" "$s"
    else
        printf '%02dm%02ds' "$m" "$s"
    fi
}

# Parse decimal ratio ("2.0", "1.5", "0.75", "off") into integer permille (2000, 1500, 750, 0) — pure bash!
parse_ratio_mille() {
    local r="${1,,}"
    [[ -z "$r" || "$r" == "off" || "$r" == "none" || "$r" == "0" || "$r" == "inf" ]] && { printf '0'; return 0; }
    if [[ "$r" =~ ^([0-9]+)(\.([0-9]+))?$ ]]; then
        local w="${BASH_REMATCH[1]}" f="${BASH_REMATCH[3]:-}"
        f="${f}000"; f="${f:0:3}"
        printf '%d' "$(( 10#$w * 1000 + 10#$f ))"
        return 0
    fi
    return 1
}

# Parse duration ("60m", "2h", "1d", "90s", "300", "off") into seconds — pure bash!
parse_duration_sec() {
    local d="${1,,}"
    [[ -z "$d" || "$d" == "off" || "$d" == "none" || "$d" == "0" || "$d" == "inf" ]] && { printf '0'; return 0; }
    if [[ "$d" =~ ^([0-9]+)([smhd]?)$ ]]; then
        local n="${BASH_REMATCH[1]}" u="${BASH_REMATCH[2]}"
        case "$u" in
            ""|s) printf '%d' "$(( 10#$n ))" ;;
            m)    printf '%d' "$(( 10#$n * 60 ))" ;;
            h)    printf '%d' "$(( 10#$n * 3600 ))" ;;
            d)    printf '%d' "$(( 10#$n * 86400 ))" ;;
        esac
        return 0
    fi
    return 1
}

# ==============================================================================
# Binary / Hex / Encoding Primitives (Pure Bash + Coreutils, 100% NUL-Safe)
# ==============================================================================

bin_to_hex() {
    od -An -tx1 -v | tr -d ' \n\r\t'
}

hex_to_bin() {
    local hex="$1"
    local i len=${#hex} out=""
    for (( i = 0; i < len; i += 2 )); do
        out+="\\x${hex:i:2}"
    done
    printf '%b' "$out"
}

str_to_hex() {
    printf '%s' "$1" | od -An -tx1 -v | tr -d ' \n\r\t'
}

hex_to_str() {
    local hex="$1"
    local i len=${#hex} byte out=""
    for (( i = 0; i < len; i += 2 )); do
        byte="${hex:i:2}"
        [[ "$byte" == "00" ]] && continue
        out+="\\x$byte"
    done
    printf '%b' "$out"
}

int_to_hex() {
    local val="$1" bytes="$2"
    printf "%0$((bytes * 2))x" "$val"
}

hex_to_int() {
    local hex="$1"
    [[ -z "$hex" ]] && { printf '0'; return; }
    printf '%u' "$(( 16#$hex ))"
}

hex_xor() {
    local a="$1" b="$2"
    local i len=${#a} out="" va vb _h
    for (( i = 0; i < len; i += 2 )); do
        va=$(( 16#${a:i:2} ))
        vb=$(( 16#${b:i:2} ))
        printf -v _h '%02x' "$(( va ^ vb ))"
        out+="$_h"
    done
    printf '%s' "$out"
}

sha1_hex_of_hex() {
    hex_to_bin "$1" | sha1sum | cut -d' ' -f1
}

sha256_hex_of_hex() {
    hex_to_bin "$1" | sha256sum | cut -d' ' -f1
}

hex_urlencode() {
    local hex="$1"
    local i len=${#hex} byte val out=""
    for (( i = 0; i < len; i += 2 )); do
        byte="${hex:i:2}"
        val=$(( 16#$byte ))
        if (( (val >= 48 && val <= 57) || (val >= 65 && val <= 90) || \
              (val >= 97 && val <= 122) || val == 45 || val == 46 || \
              val == 95 || val == 126 )); then
            out+="$(printf "\\x$byte")"
        else
            out+="%${byte^^}"
        fi
    done
    printf '%s' "$out"
}

# URL percent-decode string ($1)
urldecode() {
    local s="${1//+/ }"
    printf '%b' "${s//%/\\x}"
}

# Decode Base32 (RFC 4648) string ($1) to lowercase hex (used for 32-char magnet btih)
base32_to_hex() {
    local b32="${1^^}"
    local alpha="ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
    local i ch val bits=0 buf=0 out="" _h
    for (( i = 0; i < ${#b32}; i++ )); do
        ch="${b32:i:1}"
        [[ "$ch" == "=" ]] && break
        local rest="${alpha%%$ch*}"
        val=${#rest}
        (( val >= 32 )) && continue
        buf=$(( (buf << 5) | val ))
        bits=$(( bits + 5 ))
        if (( bits >= 8 )); then
            bits=$(( bits - 8 ))
            printf -v _h '%02x' "$(( (buf >> bits) & 255 ))"
            out+="$_h"
        fi
    done
    printf '%s' "$out"
}

generate_peer_id() {
    local rand_hex
    rand_hex=$(dd if=/dev/urandom bs=6 count=1 2>/dev/null | bin_to_hex)
    PEER_ID="${CLIENT_PREFIX}${rand_hex}"
    PEER_ID_HEX=$(str_to_hex "$PEER_ID")
    DHT_NODE_ID_HEX=$(dd if=/dev/urandom bs=20 count=1 2>/dev/null | bin_to_hex)
}

# Decode 20-byte peer_id hex ($1) into human-readable client name (qBittorrent, Transmission, etc.)
decode_peer_client() {
    local pid_hex="$1"
    local s
    s=$(hex_to_str "$pid_hex")
    if [[ "$s" =~ ^-([A-Za-z0-9]{2})([0-9A-Za-z]{4})- ]]; then
        local code="${BASH_REMATCH[1]}" ver="${BASH_REMATCH[2]}" cname=""
        case "$code" in
            qB) cname="qBittorrent" ;;
            TR) cname="Transmission" ;;
            LT|lt) cname="libtorrent" ;;
            UT|UM) cname="uTorrent" ;;
            DE) cname="Deluge" ;;
            BT) cname="BitTorrent" ;;
            AZ) cname="Vuze" ;;
            SH) cname="SHaring" ;;
            RT) cname="rTorrent" ;;
            A2) cname="aria2" ;;
            FD) cname="FreeDM" ;;
            PI) cname="PicoTorrent" ;;
            WB) cname="WebTorrent" ;;
            XL) cname="Xunlei" ;;
            *)  cname="$code" ;;
        esac
        printf '%s %s.%s.%s' "$cname" "${ver:0:1}" "${ver:1:1}" "${ver:2:1}"
    elif [[ "$s" == M* ]]; then
        printf 'Mainline %s' "${s:1:5}"
    else
        printf 'Unknown'
    fi
}
sanitize_path_component() {
    local comp="$1"
    comp="${comp//\//_}"
    comp="${comp//$'\r'/}"
    comp="${comp//$'\n'/}"
    if [[ -z "$comp" || "$comp" == "." || "$comp" == ".." ]]; then
        comp="_"
    fi
    printf '%s' "$comp"
}

benc_write_str() {
    local s="$1"
    printf '%d:%s' "${#s}" "$s"
}

benc_write_int() {
    printf 'i%de' "$1"
}

# ==============================================================================
# Pure-Bash Cryptography for BitTorrent MSE/PE (768-bit DH + RC4)
# ==============================================================================

readonly MSE_P_HEX="ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74020bbea63b139b22514a08798e3404ddef9519b3cd3a431b302b0a6df25f14374fe1356d6d51c245e485b576625e7ec6f44c42e9a63a36210000000000090563"
readonly MSE_R2_HEX="a6130c9d54da3d538d001cb98c6f28c7a95d0ecbc5679266afbc083554e85ee33361bff33a35e04b112ce56282e51749d515b23cd4ace6dd3423ecee2ddc6158d4c85168a99a751f6d9f175993af6d83ff0ca2a3d838c98595f0194046281a8e"
readonly MSE_P0_INV=482229

declare -a MSE_MP=()
declare -a MSE_MR2=()
MSE_DH_INIT=0

dh_init_constants() {
    (( MSE_DH_INIT )) && return 0
    local i
    for (( i = 0; i < 32; i++ )); do
        MSE_MP[i]=$(( 16#${MSE_P_HEX:(31-i)*6:6} ))
        MSE_MR2[i]=$(( 16#${MSE_R2_HEX:(31-i)*6:6} ))
    done
    MSE_DH_INIT=1
}

dh_mont_mul() {
    local -n _a=$1 _b=$2 _r=$3
    local -a t=(0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0)
    local i j ai m c v
    for (( i = 0; i < 32; i++ )); do
        ai=${_a[i]}
        c=0
        for (( j = 0; j < 32; j++ )); do
            v=$(( t[j] + ai * _b[j] + c ))
            t[j]=$(( v & 16777215 ))
            c=$(( v >> 24 ))
        done
        v=$(( t[32] + c ))
        t[32]=$(( v & 16777215 ))
        t[33]=$(( t[33] + (v >> 24) ))

        m=$(( (t[0] * MSE_P0_INV) & 16777215 ))
        c=$(( (t[0] + m * MSE_MP[0]) >> 24 ))
        for (( j = 1; j < 32; j++ )); do
            v=$(( t[j] + m * MSE_MP[j] + c ))
            t[j-1]=$(( v & 16777215 ))
            c=$(( v >> 24 ))
        done
        v=$(( t[32] + c ))
        t[31]=$(( v & 16777215 ))
        t[32]=$(( t[33] + (v >> 24) ))
        t[33]=0
    done

    local ge=1
    if (( t[32] == 0 )); then
        for (( i = 31; i >= 0; i-- )); do
            if (( t[i] > MSE_MP[i] )); then ge=1; break; fi
            if (( t[i] < MSE_MP[i] )); then ge=0; break; fi
        done
    fi
    if (( ge )); then
        local borrow=0 d
        for (( i = 0; i < 32; i++ )); do
            d=$(( t[i] - MSE_MP[i] - borrow ))
            if (( d < 0 )); then
                _r[i]=$(( d + 16777216 ))
                borrow=1
            else
                _r[i]=$d
                borrow=0
            fi
        done
    else
        for (( i = 0; i < 32; i++ )); do _r[i]=${t[i]}; done
    fi
}

dh_modpow() {
    dh_init_constants
    local bhex="$1" ehex="$2"
    while (( ${#bhex} < 192 )); do bhex="0$bhex"; done
    local -a base res one tmp
    local i
    for (( i = 0; i < 32; i++ )); do
        base[i]=$(( 16#${bhex:(31-i)*6:6} ))
        one[i]=0
    done
    one[0]=1
    dh_mont_mul base MSE_MR2 base
    dh_mont_mul one MSE_MR2 res

    local elen=${#ehex} idx nib bit
    for (( idx = 0; idx < elen; idx++ )); do
        nib=$(( 16#${ehex:idx:1} ))
        for (( bit = 3; bit >= 0; bit-- )); do
            dh_mont_mul res res tmp
            res=("${tmp[@]}")
            if (( (nib >> bit) & 1 )); then
                dh_mont_mul res base tmp
                res=("${tmp[@]}")
            fi
        done
    done
    dh_mont_mul res one tmp
    local out="" _h
    for (( i = 31; i >= 0; i-- )); do
        printf -v _h '%06x' "${tmp[i]}"
        out+="$_h"
    done
    printf '%s' "$out"
}

dh_ensure_session_keypair() {
    [[ -n "$DH_YA_HEX" ]] && return 0
    if [[ -n "$WORKDIR" && -f "$WORKDIR/dh.key" ]]; then
        read -r DH_XA_HEX DH_YA_HEX < "$WORKDIR/dh.key" 2>/dev/null || true
        [[ -n "$DH_YA_HEX" ]] && return 0
    fi
    # Atomic lock so only ONE worker generates the 768-bit DH keypair!
    if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
        if ! mkdir "$WORKDIR/dh.lock" 2>/dev/null; then
            local w=0
            while [[ ! -f "$WORKDIR/dh.key" ]] && (( w < 60 )); do
                sleep 0.2; w=$(( w + 1 ))
            done
            if [[ -f "$WORKDIR/dh.key" ]]; then
                read -r DH_XA_HEX DH_YA_HEX < "$WORKDIR/dh.key" 2>/dev/null || true
                [[ -n "$DH_YA_HEX" ]] && return 0
            fi
        fi
    fi
    log_info "Generating 768-bit MSE/PE Diffie-Hellman keypair (pure bash)..."
    DH_XA_HEX=$(dd if=/dev/urandom bs=20 count=1 2>/dev/null | bin_to_hex)
    DH_YA_HEX=$(dh_modpow "02" "$DH_XA_HEX")
    if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
        printf '%s %s\n' "$DH_XA_HEX" "$DH_YA_HEX" > "$WORKDIR/dh.key.tmp" \
            && mv -f "$WORKDIR/dh.key.tmp" "$WORKDIR/dh.key" 2>/dev/null || true
        rm -rf "$WORKDIR/dh.lock" 2>/dev/null || true
    fi
}

declare -a RC4_OUT_S=()
RC4_OUT_I=0; RC4_OUT_J=0
declare -a RC4_IN_S=()
RC4_IN_I=0; RC4_IN_J=0

# Pure-Bash RC4 stream cipher (20-byte MSE/PE keys, 1024-byte drop, zero external deps!)
rc4_init_state() {
    local dir="$1" key_hex="$2"
    local -n _S="RC4_${dir}_S"
    local -n _I="RC4_${dir}_I"
    local -n _J="RC4_${dir}_J"

    local klen=$(( ${#key_hex} / 2 ))
    local -a kb=()
    local i j=0 tmp
    for (( i = 0; i < klen; i++ )); do kb[i]=$(( 16#${key_hex:i*2:2} )); done
    for (( i = 0; i < 256; i++ )); do _S[i]=$i; done
    for (( i = 0; i < 256; i++ )); do
        j=$(( (j + _S[i] + kb[i % klen]) & 255 ))
        tmp=${_S[i]}; _S[i]=${_S[j]}; _S[j]=$tmp
    done
    _I=0; _J=0
    local k
    for (( k = 0; k < 1024; k++ )); do
        _I=$(( (_I + 1) & 255 ))
        _J=$(( (_J + _S[_I]) & 255 ))
        tmp=${_S[_I]}; _S[_I]=${_S[_J]}; _S[_J]=$tmp
    done
}

# Precomputed 256-entry hex lookup table for fast zero-printf pure-Bash RC4
declare -a HEX_TABLE=()
for (( _hi = 0; _hi < 256; _hi++ )); do
    printf -v 'HEX_TABLE[_hi]' '%02x' "$_hi"
done

RC4_RESULT=""
rc4_crypt_hex() {
    local dir="$1" data_hex="$2"
    [[ -z "$data_hex" ]] && { RC4_RESULT=""; return 0; }
    local -n _S="RC4_${dir}_S"
    local -n _I="RC4_${dir}_I"
    local -n _J="RC4_${dir}_J"

    local len=${#data_hex} p b tmp k out=""
    for (( p = 0; p < len; p += 2 )); do
        _I=$(( (_I + 1) & 255 ))
        _J=$(( (_J + _S[_I]) & 255 ))
        tmp=${_S[_I]}; _S[_I]=${_S[_J]}; _S[_J]=$tmp
        k=${_S[( _S[_I] + _S[_J] ) & 255]}
        b=$(( 16#${data_hex:p:2} ^ k ))
        out+="${HEX_TABLE[b]}"
    done
    RC4_RESULT="$out"
}

# ==============================================================================
# BitTorrent v2 (BEP 52) SHA-256 Merkle Tree Engine (Coreutils sha256sum)
# ==============================================================================

declare -a MERKLE_ZERO=()
MERKLE_ZERO[0]="0000000000000000000000000000000000000000000000000000000000000000"

merkle_zero_hash() {
    local h="$1"
    while (( ${#MERKLE_ZERO[@]} <= h )); do
        local prev="${MERKLE_ZERO[${#MERKLE_ZERO[@]}-1]}"
        MERKLE_ZERO+=("$(sha256_hex_of_hex "${prev}${prev}")")
    done
    printf '%s' "${MERKLE_ZERO[$h]}"
}

merkle_reduce_hashes() {
    local -n _nodes=$1
    local pad_hash="$2"
    local n=${#_nodes[@]}
    (( n == 0 )) && { printf '%s' "$pad_hash"; return; }
    local target=1
    while (( target < n )); do target=$(( target * 2 )); done
    local -a cur=("${_nodes[@]}")
    while (( ${#cur[@]} < target )); do cur+=("$pad_hash"); done
    while (( ${#cur[@]} > 1 )); do
        local -a next=()
        local i
        for (( i = 0; i < ${#cur[@]}; i += 2 )); do
            next+=("$(sha256_hex_of_hex "${cur[i]}${cur[i+1]}")")
        done
        cur=("${next[@]}")
    done
    printf '%s' "${cur[0]}"
}

merkle_hash_piece_file() {
    local pfile="$1" plen="$2" target_blocks="${3:-0}"
    local num_blocks=$(( (plen + BLOCK_SIZE - 1) / BLOCK_SIZE ))
    (( num_blocks == 0 )) && { printf '%s' "${MERKLE_ZERO[0]}"; return; }

    local -a leaves=()
    local b off blen h
    for (( b = 0; b < num_blocks; b++ )); do
        off=$(( b * BLOCK_SIZE ))
        blen=$(( plen - off ))
        (( blen > BLOCK_SIZE )) && blen=$BLOCK_SIZE
        h=$(dd if="$pfile" bs=16384 iflag=skip_bytes,count_bytes skip="$off" count="$blen" 2>/dev/null | sha256sum | cut -d' ' -f1)
        leaves+=("$h")
    done

    local z0="${MERKLE_ZERO[0]}"
    if (( target_blocks > 0 )); then
        while (( ${#leaves[@]} < target_blocks )); do leaves+=("$z0"); done
    fi
    merkle_reduce_hashes leaves "$z0"
}

# ==============================================================================
# Bencode Parser (100% NUL-Safe, Supports BEP 52 Empty Keys & Binary Dict Keys)
# ==============================================================================

benc_reset() {
    BENC_HEX="$1"
    BENC_LEN_HEX=${#BENC_HEX}
    BENC_POS=0
    BENC_INFO_START=-1
    BENC_INFO_END=-1
    BENC_VAL=()
    BENC_TYPE=()
    BENC_COUNT=()
    BENC_KEYS=()
}

BENC_LAST_STR_HEX=""
benc_parse_string_raw() {
    local len_hex="" ch
    while (( BENC_POS + 2 <= BENC_LEN_HEX )); do
        ch="${BENC_HEX:BENC_POS:2}"
        BENC_POS=$(( BENC_POS + 2 ))
        [[ "$ch" == "3a" ]] && break
        len_hex+="$ch"
    done
    local slen
    slen="$(hex_to_str "$len_hex")"
    [[ ! "$slen" =~ ^[0-9]+$ ]] && return 1
    local hex_len=$(( slen * 2 ))
    (( BENC_POS + hex_len > BENC_LEN_HEX )) && return 1
    BENC_LAST_STR_HEX="${BENC_HEX:BENC_POS:hex_len}"
    BENC_POS=$(( BENC_POS + hex_len ))
    return 0
}

benc_parse_node() {
    local path="$1"
    local store="${2:-1}"
    local skey="${path:-.}"

    (( BENC_POS + 2 > BENC_LEN_HEX )) && return 1
    local tag="${BENC_HEX:BENC_POS:2}"

    case "$tag" in
        69) # 'i'
            BENC_POS=$(( BENC_POS + 2 ))
            local num_hex="" ch
            while (( BENC_POS + 2 <= BENC_LEN_HEX )); do
                ch="${BENC_HEX:BENC_POS:2}"
                BENC_POS=$(( BENC_POS + 2 ))
                [[ "$ch" == "65" ]] && break
                num_hex+="$ch"
            done
            # Integers reach (( )) later, where bash would execute a[$(cmd)]
            local _n; _n=$(hex_to_str "$num_hex")
            [[ "$_n" =~ ^(0|-?[1-9][0-9]{0,17})$ ]] || return 1
            if (( store )); then
                BENC_TYPE["$skey"]="i"
                BENC_VAL["$skey"]="$(hex_to_str "$num_hex")"
            fi
            ;;
        6c) # 'l'
            BENC_POS=$(( BENC_POS + 2 ))
            local idx=0
            while (( BENC_POS + 2 <= BENC_LEN_HEX )); do
                if [[ "${BENC_HEX:BENC_POS:2}" == "65" ]]; then
                    BENC_POS=$(( BENC_POS + 2 ))
                    break
                fi
                benc_parse_node "${path}.${idx}" "$store" || return 1
                idx=$(( idx + 1 ))
            done
            if (( store )); then
                BENC_TYPE["$skey"]="l"
                BENC_COUNT["$skey"]="$idx"
            fi
            ;;
        64) # 'd'
            BENC_POS=$(( BENC_POS + 2 ))
            local count=0 keys_hex=""
            while (( BENC_POS + 2 <= BENC_LEN_HEX )); do
                if [[ "${BENC_HEX:BENC_POS:2}" == "65" ]]; then
                    BENC_POS=$(( BENC_POS + 2 ))
                    break
                fi
                benc_parse_string_raw || return 1
                local khex="$BENC_LAST_STR_HEX"
                local key_id
                if [[ "$path" == ".piece layers" ]]; then
                    key_id="$khex"
                elif [[ -z "$khex" ]]; then
                    key_id="__leaf__"
                else
                    key_id="$(hex_to_str "$khex")"
                fi
                local child_path="${path}.${key_id}"
                keys_hex+="${khex}"$'\n'

                if [[ "$child_path" == ".info" ]]; then
                    BENC_INFO_START=$(( BENC_POS / 2 ))
                    benc_parse_node "$child_path" "$store" || return 1
                    BENC_INFO_END=$(( BENC_POS / 2 ))
                else
                    benc_parse_node "$child_path" "$store" || return 1
                fi
                count=$(( count + 1 ))
            done
            if (( store )); then
                BENC_TYPE["$skey"]="d"
                BENC_COUNT["$skey"]="$count"
                BENC_KEYS["$skey"]="$keys_hex"
            fi
            ;;
        30|31|32|33|34|35|36|37|38|39)
            benc_parse_string_raw || return 1
            if (( store )); then
                BENC_TYPE["$skey"]="s"
                BENC_VAL["$skey"]="$BENC_LAST_STR_HEX"
            fi
            ;;
        *) return 1 ;;
    esac
    return 0
}

# ==============================================================================
# Magnet URI Parser (BEP 9: btih hex/base32, btmh v2, tr, dn, ws, x.pe)
# ==============================================================================

parse_magnet_uri() {
    local uri="$1"
    local qs="${uri#magnet:?}"
    TRACKERS=()
    WEBSEEDS=()
    INFO_HASH_V1=""
    INFO_HASH_V2=""
    TORRENT_NAME="magnet_download"

    local param k v
    local -a params=()
    IFS='&' read -r -a params <<< "$qs"
    for param in "${params[@]}"; do
        k="${param%%=*}"
        v="${param#*=}"
        v=$(urldecode "$v")
        case "$k" in
            xt)
                if [[ "$v" == urn:btih:* ]]; then
                    local raw="${v#urn:btih:}"
                    if (( ${#raw} == 40 )); then
                        INFO_HASH_V1="${raw,,}"
                    elif (( ${#raw} == 32 )); then
                        INFO_HASH_V1=$(base32_to_hex "$raw")
                    fi
                elif [[ "$v" == urn:btmh:1220* ]]; then
                    local raw="${v#urn:btmh:1220}"
                    (( ${#raw} == 64 )) && INFO_HASH_V2="${raw,,}"
                fi
                ;;
            dn) TORRENT_NAME=$(sanitize_path_component "$v") ;;
            tr) TRACKERS+=("$v") ;;
            ws) WEBSEEDS+=("$v") ;;
            x.pe) MANUAL_PEERS+=("$v") ;;
            so) # BEP 53 file selection; an explicit --select wins
                local n='(0|[1-9][0-9]{0,5})'
                if [[ -z "$SELECT_FILTER" && "$v" =~ ^$n(-$n)?(,$n(-$n)?)*$ ]]; then
                    SELECT_FILTER="$v"
                fi ;;
        esac
    done

    if [[ -n "$INFO_HASH_V1" && -n "$INFO_HASH_V2" ]]; then
        TORRENT_VERSION="hybrid"
        INFO_HASH_HEX="$INFO_HASH_V1"
    elif [[ -n "$INFO_HASH_V2" ]]; then
        TORRENT_VERSION="2"
        INFO_HASH_HEX="${INFO_HASH_V2:0:40}"
    elif [[ -n "$INFO_HASH_V1" ]]; then
        TORRENT_VERSION="1"
        INFO_HASH_HEX="$INFO_HASH_V1"
    else
        log_err "Invalid magnet URI: missing valid xt=urn:btih or xt=urn:btmh"
        return 1
    fi
    return 0
}

# ==============================================================================
# Torrent Metadata Loader (v1, BEP 52 v2, Hybrid, BEP 19 WebSeeds, --select)
# ==============================================================================

walk_v2_file_tree() {
    local bpath="$1" rel_prefix="$2"
    if [[ "${BENC_TYPE[${bpath}.__leaf__]:-}" == "d" ]]; then
        local flen="${BENC_VAL[${bpath}.__leaf__.length]:-0}"
        local proot="${BENC_VAL[${bpath}.__leaf__.pieces root]:-}"
        local full_path
        if [[ -n "$rel_prefix" ]]; then
            full_path="${OUT_DIR%/}/${TORRENT_NAME}/${rel_prefix}"
        else
            full_path="${OUT_DIR%/}/${TORRENT_NAME}"
        fi

        FILE_PATHS[NUM_FILES]="$full_path"
        FILE_OFFSETS[NUM_FILES]="$TOTAL_LENGTH"
        FILE_LENGTHS[NUM_FILES]="$flen"
        FILE_V2_ROOTS[NUM_FILES]="$proot"
        FILE_IS_PAD[NUM_FILES]=0

        if (( flen > 0 )); then
            local file_pcs=$(( (flen + PIECE_LENGTH - 1) / PIECE_LENGTH ))
            local layer_hex="${BENC_VAL[.piece layers.${proot}]:-}"
            local fp p_off p_sz expected_h
            for (( fp = 0; fp < file_pcs; fp++ )); do
                p_off=$(( TOTAL_LENGTH + fp * PIECE_LENGTH ))
                p_sz=$(( flen - fp * PIECE_LENGTH ))
                (( p_sz > PIECE_LENGTH )) && p_sz=$PIECE_LENGTH
                if (( file_pcs == 1 )); then
                    expected_h="$proot"
                else
                    expected_h="${layer_hex:fp*64:64}"
                fi
                PIECE_V2_HASH[NUM_PIECES]="$expected_h"
                PIECE_V2_LEN[NUM_PIECES]="$p_sz"
                PIECE_V2_OFFSET[NUM_PIECES]="$p_off"
                NUM_PIECES=$(( NUM_PIECES + 1 ))
            done
        fi

        TOTAL_LENGTH=$(( TOTAL_LENGTH + flen ))
        NUM_FILES=$(( NUM_FILES + 1 ))
        return 0
    fi

    local khex key_str comp next_rel
    while IFS= read -r khex; do
        [[ -z "$khex" ]] && continue
        key_str=$(hex_to_str "$khex")
        comp=$(sanitize_path_component "$key_str")
        next_rel="${rel_prefix:+$rel_prefix/}$comp"
        walk_v2_file_tree "${bpath}.${key_str}" "$next_rel"
    done <<< "${BENC_KEYS[$bpath]:-}"
}

load_torrent() {
    local file="$1"
    if [[ ! -f "$file" ]]; then
        log_err "Torrent file not found: $file"
        return 1
    fi

    log_dbg "Parsing torrent file: $file"
    local raw_hex
    raw_hex=$(bin_to_hex < "$file")
    benc_reset "$raw_hex"
    if ! benc_parse_node "" 1; then
        log_err "Failed to parse bencoded torrent file: $file"
        return 1
    fi

    if (( BENC_INFO_START < 0 || BENC_INFO_END <= BENC_INFO_START )); then
        log_err "Torrent missing valid 'info' dictionary"
        return 1
    fi

    local info_len=$(( BENC_INFO_END - BENC_INFO_START ))
    if [[ -n "$WORKDIR" ]]; then
        INFO_RAW_FILE="$WORKDIR/info.raw"
        dd if="$file" of="$INFO_RAW_FILE" bs=65536 iflag=skip_bytes,count_bytes \
            skip="$BENC_INFO_START" count="$info_len" 2>/dev/null
        INFO_RAW_SIZE="$info_len"
    fi

    local has_v1=0 has_v2=0
    [[ -n "${BENC_VAL[.info.pieces]:-}" ]] && has_v1=1
    if [[ "${BENC_VAL[.info.meta version]:-}" == "2" && "${BENC_TYPE[.info.file tree]:-}" == "d" ]]; then
        has_v2=1
    fi

    if (( has_v1 && has_v2 )); then TORRENT_VERSION="hybrid"
    elif (( has_v2 )); then TORRENT_VERSION="2"
    elif (( has_v1 )); then TORRENT_VERSION="1"
    else log_err "Unsupported torrent format"; return 1; fi

    if (( has_v1 )); then
        INFO_HASH_V1=$(dd if="$file" bs=65536 iflag=skip_bytes,count_bytes \
            skip="$BENC_INFO_START" count="$info_len" 2>/dev/null | sha1sum | cut -d' ' -f1)
    fi
    if (( has_v2 )); then
        INFO_HASH_V2=$(dd if="$file" bs=65536 iflag=skip_bytes,count_bytes \
            skip="$BENC_INFO_START" count="$info_len" 2>/dev/null | sha256sum | cut -d' ' -f1)
    fi

    if [[ "$TORRENT_VERSION" == "2" ]]; then
        INFO_HASH_HEX="${INFO_HASH_V2:0:40}"
    else
        INFO_HASH_HEX="$INFO_HASH_V1"
    fi

    TORRENT_NAME=$(sanitize_path_component "$(hex_to_str "${BENC_VAL[.info.name]:-}")")
    PIECE_LENGTH="${BENC_VAL[.info.piece length]:-0}"
    (( PIECE_LENGTH <= 0 )) && { log_err "Invalid piece length: $PIECE_LENGTH"; return 1; }

    [[ -n "${BENC_VAL[.comment]:-}" ]] && TORRENT_COMMENT=$(hex_to_str "${BENC_VAL[.comment]}")
    [[ -n "${BENC_VAL[.created by]:-}" ]] && TORRENT_CREATED_BY=$(hex_to_str "${BENC_VAL[.created by]}")
    [[ -n "${BENC_VAL[.creation date]:-}" ]] && TORRENT_CREATION_DATE="${BENC_VAL[.creation date]}"
    [[ -n "${BENC_VAL[.info.private]:-}" ]] && TORRENT_PRIVATE="${BENC_VAL[.info.private]}"

    # Trackers (preserve any magnet trackers already loaded)
    declare -A seen_tr=()
    local tr
    for tr in "${TRACKERS[@]}"; do seen_tr["$tr"]=1; done
    if [[ -n "${BENC_VAL[.announce]:-}" ]]; then
        tr=$(hex_to_str "${BENC_VAL[.announce]}")
        if [[ -n "$tr" && -z "${seen_tr[$tr]:-}" ]]; then TRACKERS+=("$tr"); seen_tr["$tr"]=1; fi
    fi
    local tiers="${BENC_COUNT[.announce-list]:-0}" t u tr_count
    for (( t = 0; t < tiers; t++ )); do
        tr_count="${BENC_COUNT[.announce-list.$t]:-0}"
        for (( u = 0; u < tr_count; u++ )); do
            tr=$(hex_to_str "${BENC_VAL[.announce-list.$t.$u]:-}")
            if [[ -n "$tr" && -z "${seen_tr[$tr]:-}" ]]; then TRACKERS+=("$tr"); seen_tr["$tr"]=1; fi
        done
    done

    # BEP 19 WebSeeds (url-list: string or list of strings)
    if [[ "${BENC_TYPE[.url-list]:-}" == "s" ]]; then
        local ws
        ws=$(hex_to_str "${BENC_VAL[.url-list]}")
        [[ -n "$ws" ]] && WEBSEEDS+=("$ws")
    elif [[ "${BENC_TYPE[.url-list]:-}" == "l" ]]; then
        local ws_cnt="${BENC_COUNT[.url-list]:-0}" wi ws
        for (( wi = 0; wi < ws_cnt; wi++ )); do
            ws=$(hex_to_str "${BENC_VAL[.url-list.$wi]:-}")
            [[ -n "$ws" ]] && WEBSEEDS+=("$ws")
        done
    fi

    # Files & pieces
    FILE_PATHS=(); FILE_OFFSETS=(); FILE_LENGTHS=(); FILE_V2_ROOTS=(); FILE_IS_PAD=(); FILE_SELECTED=()
    PIECE_V2_HASH=(); PIECE_V2_LEN=(); PIECE_V2_OFFSET=()
    NUM_FILES=0; TOTAL_LENGTH=0; NUM_PIECES=0

    if [[ "$TORRENT_VERSION" == "2" ]]; then
        walk_v2_file_tree ".info.file tree" ""
        if (( NUM_FILES == 1 )) && [[ "${FILE_PATHS[0]}" == "${OUT_DIR%/}/${TORRENT_NAME}/${TORRENT_NAME}" ]]; then
            FILE_PATHS[0]="${OUT_DIR%/}/${TORRENT_NAME}"
        fi
    else
        PIECES_HEX="${BENC_VAL[.info.pieces]:-}"
        if [[ -z "$PIECES_HEX" ]] || (( ${#PIECES_HEX} % 40 != 0 )); then
            log_err "Invalid v1 pieces field"; return 1
        fi
        NUM_PIECES=$(( ${#PIECES_HEX} / 40 ))

        if [[ -n "${BENC_VAL[.info.length]:-}" ]]; then
            NUM_FILES=1
            FILE_PATHS[0]="${OUT_DIR%/}/${TORRENT_NAME}"
            FILE_OFFSETS[0]=0
            FILE_LENGTHS[0]="${BENC_VAL[.info.length]}"
            FILE_IS_PAD[0]=0
            TOTAL_LENGTH="${BENC_VAL[.info.length]}"
        elif [[ "${BENC_TYPE[.info.files]:-}" == "l" ]]; then
            NUM_FILES="${BENC_COUNT[.info.files]}"
            local i j p_cnt comp rel_path flen fattr
            for (( i = 0; i < NUM_FILES; i++ )); do
                flen="${BENC_VAL[.info.files.$i.length]:-0}"
                fattr=$(hex_to_str "${BENC_VAL[.info.files.$i.attr]:-}")
                p_cnt="${BENC_COUNT[.info.files.$i.path]:-0}"
                rel_path=""
                for (( j = 0; j < p_cnt; j++ )); do
                    comp=$(sanitize_path_component "$(hex_to_str "${BENC_VAL[.info.files.$i.path.$j]:-}")")
                    rel_path="${rel_path:+$rel_path/}$comp"
                done
                FILE_PATHS[i]="${OUT_DIR%/}/${TORRENT_NAME}/${rel_path}"
                FILE_OFFSETS[i]="$TOTAL_LENGTH"
                FILE_LENGTHS[i]="$flen"
                if [[ "$fattr" == *p* ]]; then FILE_IS_PAD[i]=1; else FILE_IS_PAD[i]=0; fi
                TOTAL_LENGTH=$(( TOTAL_LENGTH + flen ))
            done
        else
            log_err "Torrent has neither info.length nor info.files"; return 1
        fi
    fi

    # Compute real payload size & file count excluding BEP 47 virtual .pad files
    REAL_TOTAL_LENGTH=0; REAL_NUM_FILES=0
    local _ri
    for (( _ri = 0; _ri < NUM_FILES; _ri++ )); do
        if (( ! FILE_IS_PAD[_ri] )); then
            REAL_TOTAL_LENGTH=$(( REAL_TOTAL_LENGTH + FILE_LENGTHS[_ri] ))
            REAL_NUM_FILES=$(( REAL_NUM_FILES + 1 ))
        fi
    done

    # Apply --select file filter
    apply_file_selection

    BENC_HEX=""; BENC_VAL=(); BENC_TYPE=(); BENC_COUNT=(); BENC_KEYS=()
    return 0
}

apply_file_selection() {
    local i
    FILE_PRIORITY=()
    if [[ -z "$SELECT_FILTER" ]]; then
        for (( i = 0; i < NUM_FILES; i++ )); do
            FILE_SELECTED[i]=1
            FILE_PRIORITY[i]=2
        done
    else
        for (( i = 0; i < NUM_FILES; i++ )); do
            FILE_SELECTED[i]=0
            FILE_PRIORITY[i]=0
        done
        local IFS=','
        local tok
        for tok in $SELECT_FILTER; do
            if [[ "$tok" =~ ^[0-9]+$ ]]; then
                (( tok < NUM_FILES )) && { FILE_SELECTED[tok]=1; FILE_PRIORITY[tok]=2; }
            elif [[ "$tok" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" k
                for (( k = a; k <= b && k < NUM_FILES; k++ )); do FILE_SELECTED[k]=1; FILE_PRIORITY[k]=2; done
            else
                for (( i = 0; i < NUM_FILES; i++ )); do
                    # shellcheck disable=SC2053
                    [[ "${FILE_PATHS[i]}" == $tok || "${FILE_PATHS[i]##*/}" == $tok ]] && { FILE_SELECTED[i]=1; FILE_PRIORITY[i]=2; }
                done
            fi
        done
        unset IFS
    fi

    # Apply --priority SPEC (e.g. "0:high,1-3:low,*.srt:high,*.nfo:skip")
    local has_custom_prio=0
    if [[ -n "$PRIORITY_SPEC" ]]; then
        has_custom_prio=1
        local IFS=','
        local ptok spec plvl pval
        for ptok in $PRIORITY_SPEC; do
            [[ "$ptok" == *:* ]] || continue
            spec="${ptok%:*}"; plvl="${ptok##*:}"; plvl="${plvl,,}"
            case "$plvl" in
                skip|off|0)   pval=0 ;;
                low|lo|1)     pval=1 ;;
                normal|med|2) pval=2 ;;
                high|hi|3)    pval=3 ;;
                *) continue ;;
            esac
            if [[ "$spec" =~ ^[0-9]+$ ]]; then
                (( spec < NUM_FILES )) && { FILE_PRIORITY[spec]=$pval; FILE_SELECTED[spec]=$(( pval > 0 ? 1 : 0 )); }
            elif [[ "$spec" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" k
                for (( k = a; k <= b && k < NUM_FILES; k++ )); do FILE_PRIORITY[k]=$pval; FILE_SELECTED[k]=$(( pval > 0 ? 1 : 0 )); done
            else
                for (( i = 0; i < NUM_FILES; i++ )); do
                    # shellcheck disable=SC2053
                    if [[ "${FILE_PATHS[i]}" == $spec || "${FILE_PATHS[i]##*/}" == $spec ]]; then
                        FILE_PRIORITY[i]=$pval; FILE_SELECTED[i]=$(( pval > 0 ? 1 : 0 ))
                    fi
                done
            fi
        done
        unset IFS
    fi

    # Build pieces/want (if any file skipped) and pieces/prio (if priorities or --first-last active)
    local any_skipped=0
    for (( i = 0; i < NUM_FILES; i++ )); do
        (( ! FILE_IS_PAD[i] && ! FILE_SELECTED[i] )) && { any_skipped=1; break; }
    done

    if [[ -n "$WORKDIR" ]]; then
        rm -rf "$WORKDIR/pieces/want" "$WORKDIR/pieces/prio"
        if (( any_skipped )); then
            mkdir -p "$WORKDIR/pieces/want"
            WANTED_PIECES=0
            local idx p_start p_len p_end f_start f_end wanted
            for (( idx = 0; idx < NUM_PIECES; idx++ )); do
                p_start=$(piece_global_offset "$idx")
                p_len=$(piece_size "$idx")
                p_end=$(( p_start + p_len ))
                wanted=0
                for (( i = 0; i < NUM_FILES; i++ )); do
                    (( ! FILE_SELECTED[i] || FILE_IS_PAD[i] )) && continue
                    f_start="${FILE_OFFSETS[i]}"
                    f_end=$(( f_start + FILE_LENGTHS[i] ))
                    if (( f_end > p_start && f_start < p_end )); then
                        wanted=1; break
                    fi
                done
                if (( wanted )); then
                    : > "$WORKDIR/pieces/want/$idx"
                    WANTED_PIECES=$(( WANTED_PIECES + 1 ))
                fi
            done
        else
            WANTED_PIECES=$NUM_PIECES
        fi

        if (( has_custom_prio || FIRST_LAST )); then
            mkdir -p "$WORKDIR/pieces/prio"
            local idx f_start f_end p0 p1 pi cur_pr pr
            # Assign file priorities to pieces (fast O(files + pieces) loop!)
            if (( has_custom_prio && PIECE_LENGTH > 0 )); then
                for (( i = 0; i < NUM_FILES; i++ )); do
                    (( FILE_IS_PAD[i] || ! FILE_SELECTED[i] || FILE_LENGTHS[i] == 0 )) && continue
                    pr="${FILE_PRIORITY[i]:-2}"
                    (( pr == 2 )) && continue
                    p0=$(( FILE_OFFSETS[i] / PIECE_LENGTH ))
                    p1=$(( (FILE_OFFSETS[i] + FILE_LENGTHS[i] - 1) / PIECE_LENGTH ))
                    for (( pi = p0; pi <= p1 && pi < NUM_PIECES; pi++ )); do
                        cur_pr=0
                        [[ -f "$WORKDIR/pieces/prio/$pi" ]] && read -r cur_pr < "$WORKDIR/pieces/prio/$pi" 2>/dev/null || cur_pr=0
                        (( pr > cur_pr )) && printf '%d\n' "$pr" > "$WORKDIR/pieces/prio/$pi"
                    done
                done
            fi
            # First & Last piece priority (=4, highest!) for instant video/archive preview
            if (( FIRST_LAST && PIECE_LENGTH > 0 )); then
                for (( i = 0; i < NUM_FILES; i++ )); do
                    (( FILE_IS_PAD[i] || ! FILE_SELECTED[i] || FILE_LENGTHS[i] == 0 )) && continue
                    p0=$(( FILE_OFFSETS[i] / PIECE_LENGTH ))
                    p1=$(( (FILE_OFFSETS[i] + FILE_LENGTHS[i] - 1) / PIECE_LENGTH ))
                    (( p0 < NUM_PIECES )) && printf '4\n' > "$WORKDIR/pieces/prio/$p0"
                    (( p1 < NUM_PIECES )) && printf '4\n' > "$WORKDIR/pieces/prio/$p1"
                done
            fi
        fi
    else
        WANTED_PIECES=$NUM_PIECES
    fi
}

is_piece_wanted() {
    local idx="$1"
    [[ ! -d "$WORKDIR/pieces/want" ]] && return 0
    [[ -f "$WORKDIR/pieces/want/$idx" ]]
}

piece_size() {
    local idx="$1"
    if [[ "$TORRENT_VERSION" == "2" ]]; then
        printf '%d' "${PIECE_V2_LEN[$idx]}"
    elif (( idx == NUM_PIECES - 1 )); then
        printf '%d' "$(( TOTAL_LENGTH - idx * PIECE_LENGTH ))"
    else
        printf '%d' "$PIECE_LENGTH"
    fi
}

piece_global_offset() {
    local idx="$1"
    if [[ "$TORRENT_VERSION" == "2" ]]; then
        printf '%d' "${PIECE_V2_OFFSET[$idx]}"
    else
        printf '%d' "$(( idx * PIECE_LENGTH ))"
    fi
}

LAST_GOT_HASH=""
LAST_EXP_HASH=""
verify_piece_file() {
    local idx="$1" pfile="$2"
    if [[ "$TORRENT_VERSION" == "2" ]]; then
        local plen="${PIECE_V2_LEN[$idx]}"
        local exp="${PIECE_V2_HASH[$idx]}"
        # If piece layer was fetched dynamically via BEP 52 HASH_REQUEST (v2 magnet), load it!
        if [[ -z "$exp" && -n "$WORKDIR" ]]; then
            local p_off="${PIECE_V2_OFFSET[$idx]}" i
            for (( i = 0; i < NUM_FILES; i++ )); do
                if (( p_off >= FILE_OFFSETS[i] && p_off < FILE_OFFSETS[i] + FILE_LENGTHS[i] )); then
                    local froot="${FILE_V2_ROOTS[i]:-}"
                    if [[ -n "$froot" && -f "$WORKDIR/v2_layers/$froot" ]]; then
                        local fp=$(( (p_off - FILE_OFFSETS[i]) / PIECE_LENGTH ))
                        local lhex=""
                        IFS= read -r lhex < "$WORKDIR/v2_layers/$froot" 2>/dev/null || true
                        exp="${lhex:fp*64:64}"
                        PIECE_V2_HASH[idx]="$exp"
                    fi
                    break
                fi
            done
        fi
        [[ -z "$exp" ]] && return 1
        local target_blocks=$(( PIECE_LENGTH / BLOCK_SIZE ))
        local p_off="${PIECE_V2_OFFSET[$idx]}" i is_single=0
        for (( i = 0; i < NUM_FILES; i++ )); do
            if (( FILE_OFFSETS[i] == p_off && FILE_LENGTHS[i] <= PIECE_LENGTH )); then
                is_single=1; break
            fi
        done
        local got
        if (( is_single )); then
            got=$(merkle_hash_piece_file "$pfile" "$plen" 0)
        else
            got=$(merkle_hash_piece_file "$pfile" "$plen" "$target_blocks")
        fi
        LAST_GOT_HASH="$got"; LAST_EXP_HASH="$exp"
        [[ "$got" == "$exp" ]]
    else
        local exp="${PIECES_HEX:idx*40:40}"
        local got
        got=$(sha1sum "$pfile" | cut -d' ' -f1)
        LAST_GOT_HASH="$got"; LAST_EXP_HASH="$exp"
        [[ "$got" == "$exp" ]]
    fi
}

# ==============================================================================
# Storage Engine
# ==============================================================================

# Check available disk space via GNU coreutils df before allocating files
check_disk_space() {
    local target_dir="${OUT_DIR%/}"
    mkdir -p "$target_dir" 2>/dev/null || return 0
    local need_bytes=0 i cur_sz
    for (( i = 0; i < NUM_FILES; i++ )); do
        (( FILE_IS_PAD[i] || ! FILE_SELECTED[i] )) && continue
        cur_sz=0
        [[ -f "${FILE_PATHS[i]}" ]] && cur_sz=$(stat -c %s "${FILE_PATHS[i]}" 2>/dev/null || echo 0)
        if (( FILE_LENGTHS[i] > cur_sz )); then
            need_bytes=$(( need_bytes + FILE_LENGTHS[i] - cur_sz ))
        fi
    done
    (( need_bytes <= 0 )) && return 0

    local avail_bytes=0 _fs _tot _used _av _rest
    while read -r _fs _tot _used _av _rest; do
        [[ "$_av" =~ ^[0-9]+$ ]] && avail_bytes="$_av"
    done < <(df -PB1 "$target_dir" 2>/dev/null | tail -n 1)
    (( avail_bytes <= 0 )) && return 0

    if (( avail_bytes < 1048576 )); then
        log_err "Disk full on '$target_dir': only $(format_bytes "$avail_bytes") free, need $(format_bytes "$need_bytes")!"
        return 1
    elif (( avail_bytes < need_bytes )); then
        log_warn "Low disk space on '$target_dir': $(format_bytes "$avail_bytes") free, torrent needs $(format_bytes "$need_bytes")"
    fi
    return 0
}

# Move completed files from TEMP_DIR to FINAL_OUT_DIR (works across filesystems) and update FILE_PATHS
move_temp_to_final() {
    local src_root="$1" dst_root="$2"
    [[ -z "$src_root" || -z "$dst_root" || "$src_root" == "$dst_root" ]] && return 0
    log_info "Moving completed files: $src_root -> $dst_root ..."
    local i old_p rel new_p new_d ok_all=1
    for (( i = 0; i < NUM_FILES; i++ )); do
        (( FILE_IS_PAD[i] || ! FILE_SELECTED[i] )) && continue
        old_p="${FILE_PATHS[i]}"
        [[ ! -f "$old_p" ]] && continue
        rel="${old_p#${src_root%/}/}"
        new_p="${dst_root%/}/${rel}"
        new_d="${new_p%/*}"
        mkdir -p "$new_d" || { ok_all=0; continue; }
        if mv -f "$old_p" "$new_p" 2>/dev/null || { cp -a "$old_p" "$new_p" && rm -f "$old_p"; }; then
            FILE_PATHS[i]="$new_p"
        else
            ok_all=0
        fi
    done
    if (( ok_all )); then
        OUT_DIR="$dst_root"
        [[ -n "$WORKDIR" ]] && printf '%s\n' "$OUT_DIR" > "$WORKDIR/incoming_outdir" 2>/dev/null || true
        rmdir "${src_root%/}/${TORRENT_NAME}" 2>/dev/null || true
        log_ok "Moved completed files to $dst_root"
    else
        log_warn "Some files could not be moved to $dst_root"
    fi
}

# Run user --on-complete hook with torrent metadata in env vars
run_on_complete_hook() {
    [[ -z "$ON_COMPLETE_CMD" ]] && return 0
    log_info "Running --on-complete hook..."
    (
        export SHARING_NAME="$TORRENT_NAME"
        export SHARING_HASH="$INFO_HASH_HEX"
        export SHARING_DIR="$OUT_DIR"
        export SHARING_SIZE="$TOTAL_LENGTH"
        export SHARING_FILES="$NUM_FILES"
        bash -c "$ON_COMPLETE_CMD" >/dev/null 2>&1
    ) &
}

storage_init() {
    local i dir
    for (( i = 0; i < NUM_FILES; i++ )); do
        (( FILE_IS_PAD[i] )) && continue
        (( ! FILE_SELECTED[i] )) && continue
        dir="${FILE_PATHS[i]%/*}"
        mkdir -p "$dir" || return 1
        if [[ ! -f "${FILE_PATHS[i]}" ]]; then
            truncate -s "${FILE_LENGTHS[i]}" "${FILE_PATHS[i]}" || return 1
        else
            local cur_sz
            cur_sz=$(stat -c %s "${FILE_PATHS[i]}" 2>/dev/null || echo 0)
            if (( cur_sz < FILE_LENGTHS[i] )); then
                truncate -s "${FILE_LENGTHS[i]}" "${FILE_PATHS[i]}" || return 1
            fi
        fi
    done
    return 0
}

storage_write_piece() {
    local idx="$1" src_file="$2"
    local p_start p_len p_end
    p_start=$(piece_global_offset "$idx")
    p_len=$(piece_size "$idx")
    p_end=$(( p_start + p_len ))

    local i f_start f_end ov_start ov_end ov_len src_off dst_off
    for (( i = 0; i < NUM_FILES; i++ )); do
        f_start="${FILE_OFFSETS[i]}"
        f_end=$(( f_start + FILE_LENGTHS[i] ))
        (( f_end <= p_start )) && continue
        (( f_start >= p_end )) && break

        ov_start=$(( p_start > f_start ? p_start : f_start ))
        ov_end=$(( p_end < f_end ? p_end : f_end ))
        ov_len=$(( ov_end - ov_start ))
        (( ov_len <= 0 )) && continue
        (( FILE_IS_PAD[i] || ! FILE_SELECTED[i] )) && continue

        src_off=$(( ov_start - p_start ))
        dst_off=$(( ov_start - f_start ))

        dd if="$src_file" of="${FILE_PATHS[i]}" bs=65536 \
            iflag=skip_bytes,count_bytes oflag=seek_bytes \
            skip="$src_off" count="$ov_len" seek="$dst_off" \
            conv=notrunc 2>/dev/null || return 1
    done
    return 0
}

storage_read_range() {
    local g_start="$1" g_len="$2"
    local g_end=$(( g_start + g_len ))

    local i f_start f_end ov_start ov_end ov_len src_off
    for (( i = 0; i < NUM_FILES; i++ )); do
        f_start="${FILE_OFFSETS[i]}"
        f_end=$(( f_start + FILE_LENGTHS[i] ))
        (( f_end <= g_start )) && continue
        (( f_start >= g_end )) && break

        ov_start=$(( g_start > f_start ? g_start : f_start ))
        ov_end=$(( g_end < f_end ? g_end : f_end ))
        ov_len=$(( ov_end - ov_start ))
        (( ov_len <= 0 )) && continue

        src_off=$(( ov_start - f_start ))
        if (( FILE_IS_PAD[i] )) || [[ ! -f "${FILE_PATHS[i]}" ]]; then
            dd if=/dev/zero bs=65536 iflag=count_bytes count="$ov_len" 2>/dev/null || return 1
        else
            dd if="${FILE_PATHS[i]}" bs=65536 iflag=skip_bytes,count_bytes \
                skip="$src_off" count="$ov_len" 2>/dev/null || return 1
        fi
    done
    return 0
}

# ==============================================================================
# IP Filter (ipfilter.dat), Peer Auto-Ban & Fast-Resume (.resume)
# ==============================================================================

ipv4_to_int() {
    local ip="$1"
    if [[ "$ip" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        printf '%u' "$(( (10#${BASH_REMATCH[1]} << 24) | (10#${BASH_REMATCH[2]} << 16) | (10#${BASH_REMATCH[3]} << 8) | 10#${BASH_REMATCH[4]} ))"
        return 0
    fi
    return 1
}

load_ipfilter() {
    [[ -z "$IPFILTER_FILE" ]] && return 0
    if [[ ! -f "$IPFILTER_FILE" ]]; then
        log_warn "IP filter file not found: $IPFILTER_FILE"
        return 0
    fi
    IPFILTER_STARTS=(); IPFILTER_ENDS=()
    local line s_ip e_ip s_int e_int
    while IFS= read -r line; do
        line="${line%%#*}"
        line="${line// /}"
        [[ -z "$line" ]] && continue
        if [[ "$line" == *-* ]]; then
            s_ip="${line%%-*}"
            e_ip="${line#*-}"; e_ip="${e_ip%%,*}"
            s_int=$(ipv4_to_int "$s_ip") || continue
            e_int=$(ipv4_to_int "$e_ip") || continue
            IPFILTER_STARTS+=("$s_int"); IPFILTER_ENDS+=("$e_int")
        else
            s_ip="${line%%,*}"
            s_int=$(ipv4_to_int "$s_ip") || continue
            IPFILTER_STARTS+=("$s_int"); IPFILTER_ENDS+=("$s_int")
        fi
    done < "$IPFILTER_FILE"
    log_info "Loaded ${#IPFILTER_STARTS[@]} IP filter range(s) from $IPFILTER_FILE"
}

ip_is_blocked() {
    local ip="$1"
    ip="${ip#\[}"; ip="${ip%\]}"
    # Check dynamic auto-ban list
    if [[ -n "$WORKDIR" && -f "$WORKDIR/peers/banned" ]]; then
        local b
        while IFS= read -r b; do
            [[ "$b" == "$ip" ]] && return 0
        done < "$WORKDIR/peers/banned"
    fi
    # Check static IP filter ranges (IPv4)
    if (( ${#IPFILTER_STARTS[@]} > 0 )); then
        local ip_int i
        ip_int=$(ipv4_to_int "$ip") || return 1
        for (( i = 0; i < ${#IPFILTER_STARTS[@]}; i++ )); do
            if (( ip_int >= IPFILTER_STARTS[i] && ip_int <= IPFILTER_ENDS[i] )); then
                return 0
            fi
        done
    fi
    return 1
}

peer_record_strike() {
    local ip="$1"
    (( BAN_THRESHOLD <= 0 )) && return 1
    local safe="${ip//:/_}"
    local sfile="$WORKDIR/peers/strikes/$safe"
    local cnt=0
    [[ -f "$sfile" ]] && read -r cnt < "$sfile" 2>/dev/null || cnt=0
    cnt=$(( cnt + 1 ))
    printf '%d\n' "$cnt" > "$sfile"
    if (( cnt >= BAN_THRESHOLD )); then
        printf '%s\n' "$ip" >> "$WORKDIR/peers/banned"
        log_warn "Auto-banned peer $ip ($cnt bad pieces/blocks)"
        return 0 # banned!
    fi
    return 1
}

resume_file_path() {
    printf '%s/.%s.resume' "${OUT_DIR%/}" "$INFO_HASH_HEX"
}

resume_save() {
    (( ! ENABLE_RESUME )) || [[ -z "$INFO_HASH_HEX" || -z "$WORKDIR" ]] && return 0
    local rfile
    rfile=$(resume_file_path)
    mkdir -p "${OUT_DIR%/}" 2>/dev/null || return 0
    {
        printf 'SHARING_RESUME_V1 %s %d\n' "$INFO_HASH_HEX" "$NUM_PIECES"
        local i sz mt
        for (( i = 0; i < NUM_FILES; i++ )); do
            (( FILE_IS_PAD[i] || ! FILE_SELECTED[i] )) && continue
            [[ -f "${FILE_PATHS[i]}" ]] || continue
            read -r sz mt < <(stat -c '%s %Y' "${FILE_PATHS[i]}" 2>/dev/null || echo "0 0")
            printf 'FILE %d %s %s\n' "$i" "$sz" "$mt"
        done
        local hlist="" hf
        for hf in "$WORKDIR"/pieces/have/*; do
            [[ -f "$hf" ]] || continue
            hlist+="${hf##*/} "
        done
        printf 'HAVE %s\n' "$hlist"
    } > "${rfile}.tmp" && mv -f "${rfile}.tmp" "$rfile" 2>/dev/null || true
}

resume_try_load() {
    (( ! ENABLE_RESUME )) && return 1
    local rfile
    rfile=$(resume_file_path)
    [[ ! -f "$rfile" ]] && return 1

    local magic ih np
    read -r magic ih np < "$rfile" || return 1
    [[ "$magic" != "SHARING_RESUME_V1" || "$ih" != "$INFO_HASH_HEX" || "$np" != "$NUM_PIECES" ]] && return 1

    local tag a b c have_line="" valid=1 checked_files=0
    while read -r tag a b c; do
        if [[ "$tag" == "FILE" ]]; then
            [[ "$a" =~ ^(0|[1-9][0-9]{0,8})$ ]] || { valid=0; break; }
            [[ ! -f "${FILE_PATHS[a]:-}" ]] && { valid=0; break; }
            local cur_sz cur_mt
            read -r cur_sz cur_mt < <(stat -c '%s %Y' "${FILE_PATHS[a]}" 2>/dev/null || echo "0 0")
            if [[ "$cur_sz" != "$b" || "$cur_mt" != "$c" ]]; then
                valid=0; break
            fi
            checked_files=$(( checked_files + 1 ))
        elif [[ "$tag" == "HAVE" ]]; then
            have_line="$a $b $c"
        fi
    done < "$rfile"

    (( ! valid || checked_files == 0 )) && return 1

    local idx restored=0
    for idx in $have_line; do
        if [[ "$idx" =~ ^[0-9]+$ ]] && (( idx < NUM_PIECES )) && is_piece_wanted "$idx"; then
            : > "$WORKDIR/pieces/have/$idx"
            restored=$(( restored + 1 ))
        fi
    done
    log_ok "Fast-resume: restored $restored / $WANTED_PIECES pieces from cache (0 re-hashing!)"
    return 0
}

verify_existing_pieces() {
    local force_recheck="${1:-0}"
    if (( ! force_recheck )) && [[ "$MODE" == "download" || "$MODE" == "_job" ]] && resume_try_load; then
        return 0
    fi
    local any_exists=0 i
    for (( i = 0; i < NUM_FILES; i++ )); do
        (( FILE_IS_PAD[i] || ! FILE_SELECTED[i] )) && continue
        if [[ -f "${FILE_PATHS[i]}" ]]; then
            local sz
            sz=$(stat -c %s "${FILE_PATHS[i]}" 2>/dev/null || echo 0)
            (( sz > 0 )) && any_exists=1
        fi
    done
    (( ! any_exists )) && return 0

    local workers=$(( THREADS < NUM_PIECES ? THREADS : NUM_PIECES ))
    (( workers < 1 )) && workers=1
    log_info "Verifying $NUM_PIECES pieces in parallel ($workers threads, v$TORRENT_VERSION)..."

    local w
    for (( w = 0; w < workers; w++ )); do
        (
            local idx p_off p_len tmp_p="$WORKDIR/ver_w${w}.bin"
            for (( idx = w; idx < NUM_PIECES; idx += workers )); do
                is_piece_wanted "$idx" || continue
                p_off=$(piece_global_offset "$idx")
                p_len=$(piece_size "$idx")
                storage_read_range "$p_off" "$p_len" > "$tmp_p"
                if verify_piece_file "$idx" "$tmp_p"; then
                    : > "$WORKDIR/pieces/have/$idx"
                fi
            done
            rm -f "$tmp_p"
        ) &
    done
    wait

    local have_cnt
    have_cnt=$(ls -1 "$WORKDIR/pieces/have" 2>/dev/null | wc -l)
    log_ok "Verified: $have_cnt / $WANTED_PIECES wanted pieces valid"
    return 0
}

# ==============================================================================
# Tracker Clients (HTTP & UDP) + BEP 5 DHT Kademlia Client (Pure /dev/udp)
# ==============================================================================

parse_compact_peers() {
    local hex="$1" out_file="$2"
    local len=${#hex} i b1 b2 b3 b4 port added=0
    for (( i = 0; i + 12 <= len; i += 12 )); do
        b1=$(( 16#${hex:i:2} ))
        b2=$(( 16#${hex:i+2:2} ))
        b3=$(( 16#${hex:i+4:2} ))
        b4=$(( 16#${hex:i+6:2} ))
        port=$(( 16#${hex:i+8:4} ))
        (( port == 0 || b1 == 0 || b1 == 255 )) && continue
        printf '%d.%d.%d.%d:%d\n' "$b1" "$b2" "$b3" "$b4" "$port" >> "$out_file"
        added=$(( added + 1 ))
    done
    printf '%d' "$added"
}

# BEP 7: Parse compact 18-byte IPv6 peer list (16B addr + 2B port) -> [addr]:port
# Automatically converts IPv4-mapped IPv6 (::ffff:a.b.c.d) to IPv4 and skips bogus 0000:: addresses!
parse_compact_peers6() {
    local hex="$1" out_file="$2"
    local len=${#hex} i port added=0 prefix
    for (( i = 0; i + 36 <= len; i += 36 )); do
        port=$(( 16#${hex:i+32:4} ))
        (( port == 0 )) && continue
        prefix="${hex:i:24}"
        if [[ "$prefix" == "00000000000000000000ffff" ]]; then
            local b1=$(( 16#${hex:i+24:2} )) b2=$(( 16#${hex:i+26:2} ))
            local b3=$(( 16#${hex:i+28:2} )) b4=$(( 16#${hex:i+30:2} ))
            (( b1 == 0 || b1 == 255 )) && continue
            printf '%d.%d.%d.%d:%d\n' "$b1" "$b2" "$b3" "$b4" "$port" >> "$out_file"
            added=$(( added + 1 ))
            continue
        elif [[ "$prefix" == "000000000000000000000000" ]]; then
            # Skip unspecified / loopback-only bogus ::x addresses unless explicit ::1
            [[ "${hex:i+24:8}" != "00000001" ]] && continue
        fi
        printf '[%s:%s:%s:%s:%s:%s:%s:%s]:%d\n' \
            "${hex:i:4}" "${hex:i+4:4}" "${hex:i+8:4}" "${hex:i+12:4}" \
            "${hex:i+16:4}" "${hex:i+20:4}" "${hex:i+24:4}" "${hex:i+28:4}" "$port" >> "$out_file"
        added=$(( added + 1 ))
    done
    printf '%d' "$added"
}

decode_chunked_hex() {
    local hex="$1"
    local pos=0 total=${#hex} out=""
    while (( pos < total )); do
        local line_hex=""
        while (( pos + 4 <= total )); do
            if [[ "${hex:pos:4}" == "0d0a" ]]; then pos=$(( pos + 4 )); break; fi
            line_hex+="${hex:pos:2}"; pos=$(( pos + 2 ))
        done
        local size_str
        size_str=$(hex_to_str "$line_hex")
        size_str="${size_str%%;*}"; size_str="${size_str// /}"
        [[ -z "$size_str" ]] && break
        local chunk_len=$(( 16#$size_str ))
        (( chunk_len == 0 )) && break
        out+="${hex:pos:chunk_len*2}"
        pos=$(( pos + chunk_len * 2 + 4 ))
    done
    printf '%s' "$out"
}

# ==============================================================================
# Network guards: endpoint validation and proxy / interface (fail-closed)
# ==============================================================================
# Hosts and ports come from torrents, trackers and peers, and end up in socat
# address strings, where ",", "!!" and ":" have a meaning.
valid_endpoint() {
    local h="$1" p="$2"
    h="${h#\[}"; h="${h%\]}"
    [[ "$h" =~ ^[A-Za-z0-9._-]+$ || "$h" =~ ^[0-9A-Fa-f.]*:[0-9A-Fa-f:.]+$ ]] || return 1
    [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] && (( p <= 65535 ))
}

privacy_on() { [[ -n "$PROXY_URL$BIND_IFACE" ]]; }

apply_privacy_mode() {
    privacy_on || return 0
    (( HAS_SOCAT )) || { log_err "--proxy/--interface requires socat"; exit 1; }
    if [[ -n "$PROXY_URL" && ! "$PROXY_URL" =~ ^(socks5://[A-Za-z0-9._-]+:[0-9]+|http://[A-Za-z0-9._-]+(:[0-9]+)?)$ ]]; then
        log_err "Unsupported --proxy URL (use socks5://host:port or http://host[:port], no user:pass)"; exit 1
    fi
    if [[ -n "$BIND_IFACE" && ! "$BIND_IFACE" =~ ^[A-Za-z0-9._@-]+$ ]]; then
        log_err "Invalid --interface name"; exit 1
    fi
    # Nothing that cannot be routed through the proxy/interface may run
    ENABLE_DHT=0; ENABLE_LSD=0; ENABLE_UPNP=0; ENABLE_NATPMP=0
    ENABLE_UTP=0; UTP_ONLY=0; LISTEN_ENABLED=0
}

# http_get HOST PORT IS_TLS PATH EXTRA_HEADERS OUT_FILE TIMEOUT
http_get() {
    local host="${1#\[}" port="$2" tls="$3" path="$4" extra="$5" out="$6" tmo="$7"
    host="${host%\]}"
    valid_endpoint "$host" "$port" || { log_dbg "Rejected endpoint: $1:$port"; return 1; }
    [[ "$path" == *[[:space:][:cntrl:]]* ]] && return 1
    local shost="$host"; [[ "$host" == *:* ]] && shost="[$host]"
    local req target="" bind=""
    printf -v req 'GET %s HTTP/1.1\r\nHost: %s:%s\r\n%sUser-Agent: SHaring/%s\r\nAccept: */*\r\nConnection: close\r\n\r\n' \
        "$path" "$shost" "$port" "$extra" "$VERSION"
    [[ -n "$BIND_IFACE" ]] && bind=",so-bindtodevice=${BIND_IFACE}"

    if [[ -n "$PROXY_URL" ]]; then
        (( tls )) && { log_warn "HTTPS via --proxy is not supported, skipped: $host"; return 1; }
        if [[ "$PROXY_URL" == socks5://* ]]; then
            target="SOCKS5-CONNECT:${PROXY_URL#socks5://}:${shost}:${port}${bind}"
        else
            local pr="${PROXY_URL#http://}" pp=8080
            [[ "$pr" == *:* ]] && pp="${pr##*:}"
            target="PROXY:${pr%:*}:${shost}:${port},proxyport=${pp}${bind}"
        fi
    elif (( tls )); then
        local sni=""; [[ ! "$host" =~ ^([0-9.]+|.*:.*)$ ]] && sni=",snihost=$host"
        if (( HAS_SOCAT )); then
            target="OPENSSL:${shost}:${port},verify=$(( TLS_INSECURE ? 0 : 1 ))${sni}${bind}"
        else
            local -a v=(); (( TLS_INSECURE )) || v=(-verify_return_error)
            printf '%s' "$req" | timeout "$tmo" openssl s_client -quiet -ign_eof "${v[@]}" \
                -servername "$host" -connect "${shost}:${port}" 2>/dev/null > "$out"
        fi
    elif [[ -n "$bind" ]]; then
        target="TCP:${shost}:${port}${bind}"
    else
        timeout "$tmo" bash -c 'exec 3<>"/dev/tcp/$1/$2" || exit 1; printf "%s" "$3" >&3; cat <&3 > "$4"' \
            _ "$host" "$port" "$req" "$out" 2>/dev/null
    fi
    if [[ -n "$target" ]]; then
        printf '%s' "$req" | timeout "$tmo" socat -t "$tmo" - "$target" 2>/dev/null > "$out"
    fi
    [[ -s "$out" ]]
}

tracker_announce_http() {
    local url="$1" event="${2:-started}" downloaded="${3:-0}" uploaded="${4:-0}" left="${5:-$TOTAL_LENGTH}" redirects="${6:-0}"
    (( redirects > 3 )) && return 1

    local is_https=0 rest
    if [[ "$url" == https://* ]]; then
        (( ! HAS_OPENSSL )) && { log_dbg "Skipping HTTPS tracker (openssl not found): $url"; return 1; }
        is_https=1
        rest="${url#https://}"
    else
        rest="${url#http://}"
    fi
    local hostport="${rest%%/*}"
    local path="/${rest#*/}"
    [[ "$rest" == "$hostport" ]] && path="/"
    local host="$hostport" port=$(( is_https ? 443 : 80 ))
    if [[ "$hostport" == \[*\]* ]]; then
        # IPv6 URL host [addr]:port
        host="${hostport#\[}"; host="${host%%\]*}"
        [[ "$hostport" == *\]:* ]] && port="${hostport##*\]:}"
    elif [[ "$hostport" == *:* ]]; then
        host="${hostport%:*}"; port="${hostport##*:}"
    fi

    local ih_enc pid_enc sep="?"
    ih_enc=$(hex_urlencode "$INFO_HASH_HEX")
    pid_enc=$(hex_urlencode "$PEER_ID_HEX")
    [[ "$path" == *"?"* ]] && sep="&"

    local query="${path}${sep}info_hash=${ih_enc}&peer_id=${pid_enc}&port=${LISTEN_PORT}&uploaded=${uploaded}&downloaded=${downloaded}&left=${left}&compact=1&numwant=50"
    [[ -n "$event" ]] && query+="&event=${event}"

    local resp_file="$WORKDIR/tr_http_${BASHPID}.bin"
    local peers_tmp="$WORKDIR/tr_peers_${BASHPID}.txt"

    http_get "$host" "$port" "$is_https" "$query" "" "$resp_file" 12 || { rm -f "$resp_file"; return 1; }

    local resp_hex
    resp_hex=$(bin_to_hex < "$resp_file")
    rm -f "$resp_file"
    [[ -z "$resp_hex" ]] && return 1

    local hdr_hex="" body_hex="" sep_marker="0d0a0d0a"
    if [[ "$resp_hex" == *"$sep_marker"* ]]; then
        hdr_hex="${resp_hex%%$sep_marker*}"
        body_hex="${resp_hex#*$sep_marker}"
    else return 1; fi

    local hdr_str status_line status_code="" location="" is_chunked=0 line lower
    hdr_str=$(hex_to_str "$hdr_hex")
    status_line="${hdr_str%%$'\r'*}"
    read -r _ status_code _ <<< "$status_line"

    while IFS= read -r line; do
        line="${line%$'\r'}"; lower="${line,,}"
        if [[ "$lower" == location:* ]]; then location="${line#*:}"; location="${location# }"
        elif [[ "$lower" == transfer-encoding:*chunked* ]]; then is_chunked=1; fi
    done <<< "$hdr_str"

    if [[ "$status_code" =~ ^30[1278]$ && -n "$location" && ( "$location" == http://* || "$location" == https://* ) ]]; then
        tracker_announce_http "$location" "$event" "$downloaded" "$uploaded" "$left" "$(( redirects + 1 ))"
        return $?
    fi
    [[ "$status_code" != "200" ]] && return 1

    (( is_chunked )) && body_hex=$(decode_chunked_hex "$body_hex")
    [[ -z "$body_hex" ]] && return 1

    benc_reset "$body_hex"
    benc_parse_node "" 1 || return 1
    if [[ -n "${BENC_VAL[.failure reason]:-}" ]]; then
        log_warn "Tracker failure ($host): $(hex_to_str "${BENC_VAL[.failure reason]}")"
        return 1
    fi

    local added=0 added6=0
    if [[ "${BENC_TYPE[.peers]:-}" == "s" ]]; then
        added=$(parse_compact_peers "${BENC_VAL[.peers]}" "$peers_tmp")
    elif [[ "${BENC_TYPE[.peers]:-}" == "l" ]]; then
        local p_cnt="${BENC_COUNT[.peers]:-0}" i pip pport
        for (( i = 0; i < p_cnt; i++ )); do
            pip=$(hex_to_str "${BENC_VAL[.peers.$i.ip]:-}")
            pport="${BENC_VAL[.peers.$i.port]:-0}"
            if [[ -n "$pip" && "$pport" != "0" ]]; then
                [[ "$pip" == *:* && "$pip" != \[* ]] && pip="[$pip]"
                printf '%s:%s\n' "$pip" "$pport" >> "$peers_tmp"
                added=$(( added + 1 ))
            fi
        done
    fi
    if [[ "${BENC_TYPE[.peers6]:-}" == "s" ]]; then
        added6=$(parse_compact_peers6 "${BENC_VAL[.peers6]}" "$peers_tmp")
        added=$(( added + added6 ))
    fi
    local proto="HTTP"; (( is_https )) && proto="HTTPS"
    log_ok "$proto tracker $host: +$added peers (seeders: ${BENC_VAL[.complete]:-?}, leechers: ${BENC_VAL[.incomplete]:-?})"
    return 0
}

tracker_announce_udp() {
    local url="$1" event="${2:-started}" downloaded="${3:-0}" uploaded="${4:-0}" left="${5:-$TOTAL_LENGTH}"
    local rest="${url#udp://}"
    local hostport="${rest%%/*}"
    local host="${hostport%:*}"
    local port="${hostport##*:}"
    [[ -z "$host" || -z "$port" || "$host" == "$port" ]] && return 1
    privacy_on && { log_dbg "UDP tracker skipped (--proxy/--interface): $host"; return 1; }
    host="${host#\[}"; host="${host%\]}"
    valid_endpoint "$host" "$port" || return 1

    local event_id=0
    case "$event" in completed) event_id=1 ;; started) event_id=2 ;; stopped) event_id=3 ;; esac

    local tx_id key
    tx_id=$(dd if=/dev/urandom bs=4 count=1 2>/dev/null | bin_to_hex)
    key=$(dd if=/dev/urandom bs=4 count=1 2>/dev/null | bin_to_hex)

    local conn_req_hex="000004172710198000000000${tx_id}"
    local resp_file="$WORKDIR/tr_udp_${BASHPID}.bin"
    local peers_tmp="$WORKDIR/tr_peers_${BASHPID}.txt"

    if ! timeout 10 bash -c '
        host="$1"; port="$2"; conn_hex="$3"; resp_file="$4"
        ih_hex="$5"; pid_hex="$6"; dl_hex="$7"; left_hex="$8"; ul_hex="$9"
        ev_hex="${10}"; key_hex="${11}"; port_hex="${12}"; tx2_hex="${13}"
        hex2bin() { local h="$1" i l=${#1} o=""; for (( i=0; i<l; i+=2 )); do o+="\\x${h:i:2}"; done; printf "%b" "$o"; }
        exec 3<>"/dev/udp/$host/$port" 2>/dev/null || exit 1
        hex2bin "$conn_hex" >&3 || exit 1
        dd bs=65536 count=1 <&3 > "$resp_file" 2>/dev/null || exit 1
        c_hex=$(od -An -tx1 -v "$resp_file" | tr -d " \n\r\t")
        (( ${#c_hex} < 32 )) || [[ "${c_hex:0:8}" != "00000000" ]] && exit 1
        conn_id="${c_hex:16:16}"
        ann_hex="${conn_id}00000001${tx2_hex}${ih_hex}${pid_hex}${dl_hex}${left_hex}${ul_hex}${ev_hex}00000000${key_hex}ffffffff${port_hex}"
        hex2bin "$ann_hex" >&3 || exit 1
        dd bs=65536 count=1 <&3 > "$resp_file" 2>/dev/null || exit 1
        exec 3<&- 3>&-
    ' _ "$host" "$port" "$conn_req_hex" "$resp_file" \
        "$INFO_HASH_HEX" "$PEER_ID_HEX" \
        "$(int_to_hex "$downloaded" 8)" "$(int_to_hex "$left" 8)" "$(int_to_hex "$uploaded" 8)" \
        "$(int_to_hex "$event_id" 4)" "$key" "$(int_to_hex "$LISTEN_PORT" 2)" "$tx_id" 2>/dev/null; then
        rm -f "$resp_file"; return 1
    fi

    local a_hex
    a_hex=$(bin_to_hex < "$resp_file")
    rm -f "$resp_file"
    if (( ${#a_hex} < 40 )) || [[ "${a_hex:0:8}" != "00000001" ]]; then return 1; fi

    local leechers seeders added
    leechers=$(hex_to_int "${a_hex:24:8}")
    seeders=$(hex_to_int "${a_hex:32:8}")
    added=$(parse_compact_peers "${a_hex:40}" "$peers_tmp")
    log_ok "UDP tracker $host: +$added peers (seeders: $seeders, leechers: $leechers)"
    return 0
}

# BEP 5 + BEP 32 (IPv6) DHT Kademlia get_peers query over /dev/udp
dht_query_node() {
    local node="$1" peers_out="$2" next_nodes_out="$3" alive_out="${4:-}"
    local host port
    if [[ "$node" == \[*\]* ]]; then
        host="${node#\[}"; host="${host%%\]*}"
        port="${node##*\]:}"
    else
        host="${node%:*}"; port="${node##*:}"
    fi
    [[ -z "$host" || -z "$port" || "$host" == "$port" ]] && return 1

    # KRPC get_peers with BEP 32 want=[n4,n6]: d1:ad2:id20:<id>9:info_hash20:<ih>4:wantl2:n42:n6ee1:q9:get_peers1:t2:sh1:y1:qe
    local q_hex
    q_hex="$(str_to_hex "d1:ad2:id20:")${DHT_NODE_ID_HEX}$(str_to_hex "9:info_hash20:")${INFO_HASH_HEX}$(str_to_hex "4:wantl2:n42:n6ee1:q9:get_peers1:t2:sh1:y1:qe")"
    local resp_file="$WORKDIR/dht_${BASHPID}.bin"

    if ! timeout 4 bash -c '
        hex2bin() { local h="$1" i l=${#1} o=""; for (( i=0; i<l; i+=2 )); do o+="\\x${h:i:2}"; done; printf "%b" "$o"; }
        exec 3<>"/dev/udp/$1/$2" 2>/dev/null || exit 1
        hex2bin "$3" >&3 || exit 1
        dd bs=65536 count=1 <&3 > "$4" 2>/dev/null || exit 1
        exec 3<&- 3>&-
    ' _ "$host" "$port" "$q_hex" "$resp_file" 2>/dev/null; then
        rm -f "$resp_file"; return 1
    fi

    local r_hex
    r_hex=$(bin_to_hex < "$resp_file")
    rm -f "$resp_file"
    [[ -z "$r_hex" ]] && return 1

    benc_reset "$r_hex"
    benc_parse_node "" 1 || return 1

    # Record responsive node for persistent DHT cache
    [[ -n "$alive_out" ]] && printf '%s\n' "$node" >> "$alive_out"

    # Extract peers from r.values (list of 6-byte IPv4 or 18-byte IPv6 compact peers)
    local added=0
    if [[ "${BENC_TYPE[.r.values]:-}" == "l" ]]; then
        local v_cnt="${BENC_COUNT[.r.values]:-0}" vi vhex a
        for (( vi = 0; vi < v_cnt; vi++ )); do
            vhex="${BENC_VAL[.r.values.$vi]:-}"
            if (( ${#vhex} == 36 )); then
                a=$(parse_compact_peers6 "$vhex" "$peers_out")
            else
                a=$(parse_compact_peers "$vhex" "$peers_out")
            fi
            added=$(( added + a ))
        done
    fi

    # BEP 5: If DHT node returned r.token, send announce_peer so others can discover US!
    if [[ -n "${BENC_VAL[.r.token]:-}" && "$LISTEN_PORT" -gt 0 ]]; then
        local tok_hex="${BENC_VAL[.r.token]}"
        local tok_len=$(( ${#tok_hex} / 2 ))
        local ann_hex
        ann_hex="$(str_to_hex "d1:ad2:id20:")${DHT_NODE_ID_HEX}$(str_to_hex "9:info_hash20:")${INFO_HASH_HEX}$(str_to_hex "4:porti${LISTEN_PORT}e5:token${tok_len}:")${tok_hex}$(str_to_hex "e1:q13:announce_peer1:t2:an1:y1:qe")"
        timeout 2 bash -c '
            hex2bin() { local h="$1" i l=${#1} o=""; for (( i=0; i<l; i+=2 )); do o+="\\x${h:i:2}"; done; printf "%b" "$o"; }
            exec 3<>"/dev/udp/$1/$2" 2>/dev/null || exit 0
            hex2bin "$3" >&3 2>/dev/null || true
            exec 3<&- 3>&-
        ' _ "$host" "$port" "$ann_hex" 2>/dev/null || true
        log_dbg "DHT: sent announce_peer to $host:$port (port $LISTEN_PORT)"
    fi

    # Extract closer IPv4 DHT nodes from r.nodes (26 bytes per node: 20B id + 4B ip + 2B port)
    if [[ "${BENC_TYPE[.r.nodes]:-}" == "s" ]]; then
        local nhex="${BENC_VAL[.r.nodes]}" nlen=${#BENC_VAL[.r.nodes]} ni b1 b2 b3 b4 nport
        for (( ni = 0; ni + 52 <= nlen; ni += 52 )); do
            b1=$(( 16#${nhex:ni+40:2} ))
            b2=$(( 16#${nhex:ni+42:2} ))
            b3=$(( 16#${nhex:ni+44:2} ))
            b4=$(( 16#${nhex:ni+46:2} ))
            nport=$(( 16#${nhex:ni+48:4} ))
            (( nport == 0 || b1 == 0 || b1 == 255 )) && continue
            printf '%d.%d.%d.%d:%d\n' "$b1" "$b2" "$b3" "$b4" "$nport" >> "$next_nodes_out"
        done
    fi

    # BEP 32: Extract closer IPv6 DHT nodes from r.nodes6 (38 bytes per node: 20B id + 16B IPv6 + 2B port)
    if [[ "${BENC_TYPE[.r.nodes6]:-}" == "s" ]]; then
        local n6="${BENC_VAL[.r.nodes6]}" n6len=${#BENC_VAL[.r.nodes6]} ni6 p6
        for (( ni6 = 0; ni6 + 76 <= n6len; ni6 += 76 )); do
            p6=$(( 16#${n6:ni6+72:4} ))
            (( p6 == 0 )) && continue
            local a6="${n6:ni6+40:32}"
            [[ "${a6:0:24}" == "000000000000000000000000" ]] && continue
            printf '[%s:%s:%s:%s:%s:%s:%s:%s]:%d\n' \
                "${a6:0:4}" "${a6:4:4}" "${a6:8:4}" "${a6:12:4}" \
                "${a6:16:4}" "${a6:20:4}" "${a6:24:4}" "${a6:28:4}" "$p6" >> "$next_nodes_out"
        done
    fi

    (( added > 0 )) && log_ok "DHT node $node: +$added peer(s)"
    return 0
}

dht_discover_peers() {
    (( ! ENABLE_DHT || TORRENT_PRIVATE )) && return 0
    privacy_on && return 0
    local hop frontier="$WORKDIR/dht_frontier.txt" next_f="$WORKDIR/dht_next.txt"
    local alive_f="$WORKDIR/dht_alive.txt" peers_out="$WORKDIR/dht_peers.txt"
    local cache_dir="${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/sharing"
    local cache_file="$cache_dir/dht_nodes.cache"
    : > "$frontier"; : > "$alive_f"; : > "$peers_out"

    # Seed frontier with cached live DHT nodes from previous sessions (if any) + bootstrap nodes
    if [[ -f "$cache_file" ]]; then
        head -n 24 "$cache_file" >> "$frontier" 2>/dev/null || true
    fi
    local dn
    for dn in "${DHT_NODES[@]}"; do printf '%s\n' "$dn" >> "$frontier"; done
    sort -u "$frontier" -o "$frontier" 2>/dev/null || true

    log_dbg "DHT (BEP 5/32): starting IPv4+IPv6 Kademlia get_peers lookup..."
    for (( hop = 0; hop < 2; hop++ )); do
        : > "$next_f"
        local node cnt=0
        while IFS= read -r node; do
            [[ -z "$node" ]] && continue
            (( cnt >= 16 )) && break
            dht_query_node "$node" "$peers_out" "$next_f" "$alive_f" &
            cnt=$(( cnt + 1 ))
        done < "$frontier"
        wait
        [[ ! -s "$next_f" ]] && break
        sort -u "$next_f" > "$frontier"
    done

    # Persist responsive DHT nodes for faster warm-start on next launch!
    if [[ -s "$alive_f" ]]; then
        mkdir -p "$cache_dir" 2>/dev/null || true
        { cat "$alive_f"; [[ -f "$cache_file" ]] && cat "$cache_file"; } 2>/dev/null \
            | sort -u | head -n 64 > "${cache_file}.tmp" \
            && mv -f "${cache_file}.tmp" "$cache_file" 2>/dev/null || true
    fi

    if [[ -s "$peers_out" ]]; then
        cat "$peers_out" >> "$WORKDIR/peers/known"
        sort -u "$WORKDIR/peers/known" -o "$WORKDIR/peers/known" 2>/dev/null || true
    fi
    rm -f "$frontier" "$next_f" "$alive_f" "$peers_out"
}

announce_all_trackers() {
    local event="${1:-started}" dl="${2:-0}" ul="${3:-0}" left="${4:-$TOTAL_LENGTH}"
    local tr
    local -a tr_pids=()
    for tr in "${TRACKERS[@]}"; do
        if [[ "$tr" == http://* || "$tr" == https://* ]]; then
            tracker_announce_http "$tr" "$event" "$dl" "$ul" "$left" &
            tr_pids+=("$!")
        elif [[ "$tr" == udp://* ]]; then
            tracker_announce_udp "$tr" "$event" "$dl" "$ul" "$left" &
            tr_pids+=("$!")
        fi
    done
    if [[ "$event" == "started" || -z "$event" ]] && (( ENABLE_DHT && ! TORRENT_PRIVATE )); then
        dht_discover_peers &
        tr_pids+=("$!")
    fi
    (( ${#tr_pids[@]} > 0 )) && wait "${tr_pids[@]}" 2>/dev/null || true

    local pf
    for pf in "$WORKDIR"/tr_peers_*.txt; do
        [[ -f "$pf" ]] || continue
        cat "$pf" >> "$WORKDIR/peers/known"
        rm -f "$pf"
    done
    if [[ -f "$WORKDIR/peers/known" ]]; then
        sort -u "$WORKDIR/peers/known" -o "$WORKDIR/peers/known" 2>/dev/null || true
    fi
    return 0
}

# ==============================================================================
# BEP 19 HTTP WebSeed Worker (over /dev/tcp with Range: bytes=...)
# ==============================================================================

http_range_fetch() {
    local url="$1" r_start="$2" r_end="$3" out_file="$4"
    local is_https=0 rest
    if [[ "$url" == https://* ]]; then
        (( ! HAS_OPENSSL )) && return 1
        is_https=1
        rest="${url#https://}"
    elif [[ "$url" == http://* ]]; then
        rest="${url#http://}"
    else
        return 1
    fi
    local hostport="${rest%%/*}"
    local path="/${rest#*/}"
    [[ "$rest" == "$hostport" ]] && path="/"
    local host="$hostport" port=$(( is_https ? 443 : 80 ))
    if [[ "$hostport" == \[*\]* ]]; then
        host="${hostport#\[}"; host="${host%%\]*}"
        [[ "$hostport" == *\]:* ]] && port="${hostport##*\]:}"
    elif [[ "$hostport" == *:* ]]; then
        host="${hostport%:*}"; port="${hostport##*:}"
    fi

    local raw_resp="$WORKDIR/ws_raw_${BASHPID}.bin"
    http_get "$host" "$port" "$is_https" "$path" "Range: bytes=${r_start}-${r_end}"$'\r\n' "$raw_resp" 15 || { rm -f "$raw_resp"; return 1; }

    # Find \r\n\r\n header boundary using od/head (binary-safe without loading big body into bash!)
    local hdr_chunk hdr_hex sep="0d0a0d0a"
    hdr_chunk=$(dd if="$raw_resp" bs=4096 count=1 2>/dev/null | bin_to_hex)
    [[ "$hdr_chunk" != *"$sep"* ]] && { rm -f "$raw_resp"; return 1; }
    hdr_hex="${hdr_chunk%%$sep*}"
    local body_off=$(( ${#hdr_hex} / 2 + 4 ))
    local hdr_str status_line status_code=""
    hdr_str=$(hex_to_str "$hdr_hex")
    status_line="${hdr_str%%$'\r'*}"
    read -r _ status_code _ <<< "$status_line"

    if [[ "$status_code" != "206" && "$status_code" != "200" ]]; then
        rm -f "$raw_resp"; return 1
    fi
    local want_len=$(( r_end - r_start + 1 ))
    dd if="$raw_resp" of="$out_file" bs=65536 iflag=skip_bytes,count_bytes \
        skip="$body_off" count="$want_len" 2>/dev/null
    rm -f "$raw_resp"
    local got_sz
    got_sz=$(stat -c %s "$out_file" 2>/dev/null || echo 0)
    (( got_sz == want_len ))
}

webseed_worker() {
    local base_url="$1"
    local my_pid=$BASHPID
    local dl_stat="$WORKDIR/stats/dl_$my_pid"
    local active_file="$WORKDIR/peers/active/webseed_${my_pid}"
    local piece_tmp="$WORKDIR/ws_piece_${my_pid}.bin"
    local dl_bytes=0

    trap 'rm -f "$piece_tmp" "$active_file" 2>/dev/null || true' EXIT
    : > "$active_file"
    printf '0\n' > "$dl_stat"

    log_info "WebSeed worker started: $base_url"

    local idx
    while [[ ! -f "$WORKDIR/stop" ]]; do
        local claimed=-1
        for (( idx = 0; idx < NUM_PIECES; idx++ )); do
            is_piece_wanted "$idx" || continue
            [[ -f "$WORKDIR/pieces/have/$idx" ]] && continue
            if mkdir "$WORKDIR/pieces/lock/$idx" 2>/dev/null; then
                printf '%s %s\n' "$my_pid" "$(date +%s)" > "$WORKDIR/pieces/lock/$idx/owner"
                claimed=$idx
                break
            fi
        done
        (( claimed < 0 )) && break

        local p_start p_len p_end ok=1
        p_start=$(piece_global_offset "$claimed")
        p_len=$(piece_size "$claimed")
        p_end=$(( p_start + p_len ))
        : > "$piece_tmp"

        if (( NUM_FILES == 1 )); then
            local url="$base_url"
            [[ "$url" == */ ]] && url="${url}${TORRENT_NAME}"
            if ! http_range_fetch "$url" "$p_start" "$(( p_end - 1 ))" "$piece_tmp"; then
                ok=0
            fi
        else
            local i f_start f_end ov_start ov_end ov_len dst_off part_tmp="$WORKDIR/ws_part_${my_pid}.bin"
            for (( i = 0; i < NUM_FILES; i++ )); do
                f_start="${FILE_OFFSETS[i]}"
                f_end=$(( f_start + FILE_LENGTHS[i] ))
                (( f_end <= p_start )) && continue
                (( f_start >= p_end )) && break
                ov_start=$(( p_start > f_start ? p_start : f_start ))
                ov_end=$(( p_end < f_end ? p_end : f_end ))
                ov_len=$(( ov_end - ov_start ))
                (( ov_len <= 0 )) && continue
                if (( FILE_IS_PAD[i] )); then
                    dd if=/dev/zero bs=65536 iflag=count_bytes count="$ov_len" >> "$piece_tmp" 2>/dev/null
                    continue
                fi
                local rel="${FILE_PATHS[i]#${OUT_DIR%/}/}"
                local url="${base_url%/}/${rel}"
                local f_off=$(( ov_start - f_start ))
                if ! http_range_fetch "$url" "$f_off" "$(( f_off + ov_len - 1 ))" "$part_tmp"; then
                    ok=0; break
                fi
                cat "$part_tmp" >> "$piece_tmp"
                rm -f "$part_tmp"
            done
        fi

        if (( ok )) && verify_piece_file "$claimed" "$piece_tmp"; then
            storage_write_piece "$claimed" "$piece_tmp"
            : > "$WORKDIR/pieces/have/$claimed"
            dl_bytes=$(( dl_bytes + p_len ))
            printf '%d\n' "$dl_bytes" > "$dl_stat"
            log_dbg "WebSeed: piece #$claimed verified & saved"
        else
            rm -rf "$WORKDIR/pieces/lock/$claimed" 2>/dev/null || true
            break
        fi
        rm -rf "$WORKDIR/pieces/lock/$claimed" 2>/dev/null || true
    done
}

# ==============================================================================
# Peer Wire Protocol + MSE/PE + BEP 6/9/10/11/16/52 + Rarest-First + Endgame
# ==============================================================================

build_our_bitfield_hex() {
    local bf_bytes=$(( (NUM_PIECES + 7) / 8 ))
    local hex="" byte_idx bit_idx piece_idx val _h
    for (( byte_idx = 0; byte_idx < bf_bytes; byte_idx++ )); do
        val=0
        for (( bit_idx = 0; bit_idx < 8; bit_idx++ )); do
            piece_idx=$(( byte_idx * 8 + bit_idx ))
            (( piece_idx >= NUM_PIECES )) && break
            if [[ -f "$WORKDIR/pieces/have/$piece_idx" ]]; then
                val=$(( val | (1 << (7 - bit_idx)) ))
            fi
        done
        printf -v _h '%02x' "$val"
        hex+="$_h"
    done
    printf '%s' "$hex"
}

sock_read_raw_hex() {
    local n="$1"
    (( n == 0 )) && return 0
    local hex
    hex=$(timeout --foreground "$READ_TIMEOUT" dd bs="$n" count=1 iflag=fullblock <&3 2>/dev/null | bin_to_hex)
    (( ${#hex} != n * 2 )) && return 1
    printf '%s' "$hex"
}

SOCK_HEX=""
# Fast recursive process-tree kill via /proc/<pid>/task/*/children (O(children), ~0.1ms!)
kill_tree() {
    local ppid="$1" sig="${2:-KILL}" f kids="" c
    for f in "/proc/$ppid/task"/*/children; do
        [[ -r "$f" ]] || continue
        kids=""
        read -r kids < "$f" 2>/dev/null || true
        for c in $kids; do
            kill_tree "$c" "$sig"
        done
    done
    kill "-$sig" "$ppid" 2>/dev/null || true
}

# Fast unbuffered header read: dd guarantees exact N-byte read(2) without stdio over-reading!
sock_read_hex() {
    local n="$1"
    (( n == 0 )) && { SOCK_HEX=""; return 0; }
    local raw
    raw=$(dd bs="$n" count=1 iflag=fullblock <&3 2>/dev/null | od -An -tx1 -v 2>/dev/null)
    raw="${raw//[ $'\n'$'\r'$'\t']/}"
    (( ${#raw} != n * 2 )) && return 1
    if (( CRYPTO_MODE == 2 )); then
        rc4_crypt_hex IN "$raw"
        SOCK_HEX="$RC4_RESULT"
    else
        SOCK_HEX="$raw"
    fi
    return 0
}

sock_write_hex() {
    local hex="$1"
    if (( CRYPTO_MODE == 2 )); then
        rc4_crypt_hex OUT "$hex"
        hex="$RC4_RESULT"
    fi
    hex_to_bin "$hex" >&4 2>/dev/null
}

sock_send_msg() {
    local msg_id="$1" payload_hex="${2:-}"
    local payload_len=$(( ${#payload_hex} / 2 ))
    local total_len=$(( 1 + payload_len ))
    sock_write_hex "$(int_to_hex "$total_len" 4)$(int_to_hex "$msg_id" 1)${payload_hex}"
}

sock_send_keepalive() { sock_write_hex "00000000"; }

# Read 4-byte message length with timeout: returns 0=ok (SOCK_HEX set), 2=timeout (socket idle/alive), 1=EOF/error
sock_read_msg_len() {
    local tmpf="$WORKDIR/mlen_${BASHPID}.bin" rc=0
    timeout --foreground "$READ_TIMEOUT" dd bs=4 count=1 iflag=fullblock of="$tmpf" <&3 2>/dev/null || rc=$?
    local sz
    sz=$(stat -c %s "$tmpf" 2>/dev/null || echo 0)
    if (( sz == 4 )); then
        local raw
        raw=$(od -An -tx1 -v "$tmpf" 2>/dev/null)
        rm -f "$tmpf"
        raw="${raw//[ $'\n'$'\r'$'\t']/}"
        (( ${#raw} != 8 )) && return 1
        if (( CRYPTO_MODE == 2 )); then
            rc4_crypt_hex IN "$raw"
            SOCK_HEX="$RC4_RESULT"
        else
            SOCK_HEX="$raw"
        fi
        return 0
    fi
    rm -f "$tmpf"
    (( rc == 124 && sz == 0 )) && return 2
    return 1
}

# Send BEP 10 Extended Handshake (msg_id=20, ext_id=0)
sock_send_ext_handshake() {
    local vstr="SHaring/${VERSION}"
    local dict="d1:md11:ut_metadatai${OUR_EXT_METADATA}e6:ut_pexi${OUR_EXT_PEX}ee"
    (( INFO_RAW_SIZE > 0 )) && dict+="13:metadata_sizei${INFO_RAW_SIZE}e"
    dict+="1:pi${LISTEN_PORT}e4:reqqi32e1:v${#vstr}:${vstr}e"
    sock_send_msg 20 "00$(str_to_hex "$dict")"
}

# Millisecond monotonic-ish wall clock via Bash 5 $EPOCHREALTIME (0 forks!)
now_ms() {
    local rt="${EPOCHREALTIME:-$(date +%s).000}"
    local s="${rt%.*}" u="${rt#*.}"
    printf '%u' "$(( 10#$s * 1000 + 10#${u:0:3} ))"
}

# ==============================================================================
# BEP 29: Basic uTP (Micro Transport Protocol) Bridge over /dev/udp + $EPOCHREALTIME
# ==============================================================================

# Return lower 32 bits of current microsecond timestamp using Bash 5 $EPOCHREALTIME (zero forks!)
utp_now_us() {
    local rt="${EPOCHREALTIME:-$(date +%s).000000}"
    local sec="${rt%.*}"
    local usec="${rt#*.}"
    usec="${usec:0:6}"
    printf '%u' "$(( (10#$sec * 1000000 + 10#$usec) & 4294967295 ))"
}

# Build 20-byte uTP header hex: type(0..4), conn_id, ts_us, ts_diff, wnd, seq, ack
utp_hdr_hex() {
    local ptype="$1" cid="$2" ts="$3" tdiff="$4" wnd="$5" seq="$6" ack="$7"
    local tv=$(( (ptype << 4) | 1 ))
    printf '%02x00%04x%08x%08x%08x%04x%04x' "$tv" "$(( cid & 65535 ))" \
        "$(( ts & 4294967295 ))" "$(( tdiff & 4294967295 ))" \
        "$(( wnd & 4294967295 ))" "$(( seq & 65535 ))" "$(( ack & 65535 ))"
}

# uTP-to-FIFO bridge (BEP 29): pure-Bash /dev/udp + $EPOCHREALTIME
# Includes: ST_SYN/ST_STATE/ST_DATA/ST_FIN, Retransmission on ACK timeout,
# Out-of-order seq_nr Reorder Buffer, and Basic LEDBAT (100ms target delay)
utp_bridge_worker() {
    local ip="$1" port="$2" to_app_fifo="$3" from_app_fifo="$4" ready_flag="$5"
    local my_pid=$BASHPID
    exec 7<>"/dev/udp/$ip/$port" 2>/dev/null || return 1

    local recv_id=$(( RANDOM & 65534 ))
    local send_id=$(( (recv_id + 1) & 65535 ))
    local seq_nr=1 ack_nr=0 ts_diff=0 base_delay=4294967295
    local pkt_file="$WORKDIR/utp_pkt_${my_pid}.bin"
    local rx_dir="$WORKDIR/utp_rx_${my_pid}"
    local state_file="$WORKDIR/utp_st_${my_pid}"
    mkdir -p "$rx_dir"

    trap 'rm -rf "$pkt_file" "$rx_dir" "$state_file" 2>/dev/null || true; exec 7<&- 7>&- 2>/dev/null || true' EXIT

    # 1. Send ST_SYN (type=4) with up to 3 retries
    local syn_ok=0 syn_try ts syn_hdr phex ptype peer_ts
    for (( syn_try = 0; syn_try < 3; syn_try++ )); do
        ts=$(utp_now_us)
        syn_hdr=$(utp_hdr_hex 4 "$recv_id" "$ts" 0 65536 "$seq_nr" 0)
        hex_to_bin "$syn_hdr" >&7 2>/dev/null || return 1
        if timeout 1.5 dd bs=65536 count=1 <&7 > "$pkt_file" 2>/dev/null; then
            phex=$(bin_to_hex < "$pkt_file")
            if (( ${#phex} >= 40 )); then
                ptype=$(( (16#${phex:0:2}) >> 4 ))
                if (( ptype == 2 )); then
                    peer_ts=$(( 16#${phex:8:8} ))
                    ack_nr=$(( 16#${phex:32:4} ))
                    ts=$(utp_now_us)
                    ts_diff=$(( (ts - peer_ts) & 4294967295 ))
                    (( ts_diff < 2000000000 )) && base_delay=$ts_diff
                    syn_ok=1
                    break
                fi
            fi
        fi
    done
    (( ! syn_ok )) && return 1

    seq_nr=$(( (seq_nr + 1) & 65535 ))
    # Shared state file between reader & writer: peer_ack_nr ts_diff base_delay last_rx_ack
    printf '%d %d %d %d\n' 1 "$ts_diff" "$base_delay" "$ack_nr" > "$state_file"
    : > "$ready_flag"
    log_dbg "uTP (BEP 29): connected to $ip:$port (conn_id=$recv_id, init_ack=$ack_nr)"

    exec 8>"$to_app_fifo" 9<"$from_app_fifo"

    # Writer subshell: sends ST_DATA with ACK wait, retransmission on timeout, and LEDBAT pacing
    (
        local out_seq=$seq_nr chunk_file="$WORKDIR/utp_out_${BASHPID}.bin" pkt_out="$WORKDIR/utp_dgram_${BASHPID}.bin"
        trap 'rm -f "$chunk_file" "$pkt_out" 2>/dev/null || true' EXIT
        while [[ ! -f "$WORKDIR/stop" ]]; do
            dd bs=1200 count=1 <&9 > "$chunk_file" 2>/dev/null || break
            local csz
            csz=$(stat -c %s "$chunk_file" 2>/dev/null || echo 0)
            (( csz == 0 )) && break

            local retry=0 acked=0 p_ack cur_td cur_bd cur_rx_ack
            while (( retry < 8 )) && [[ ! -f "$WORKDIR/stop" ]]; do
                read -r p_ack cur_td cur_bd cur_rx_ack < "$state_file" 2>/dev/null || { p_ack=0; cur_td=0; cur_bd=0; cur_rx_ack=0; }

                # Basic LEDBAT: target queuing delay = 100,000 us (100 ms)
                if (( cur_bd < 2000000000 && cur_td >= cur_bd )); then
                    local qdelay=$(( cur_td - cur_bd ))
                    (( qdelay > 100000 )) && sleep 0.02
                fi

                local now_ts hdr_h
                now_ts=$(utp_now_us)
                hdr_h=$(utp_hdr_hex 0 "$send_id" "$now_ts" "$cur_td" 65536 "$out_seq" "$cur_rx_ack")
                { hex_to_bin "$hdr_h"; cat "$chunk_file"; } > "$pkt_out"
                dd if="$pkt_out" bs=2048 count=1 >&7 2>/dev/null || break 2

                # Wait up to 350ms (in 25ms ticks) for peer ACK covering out_seq
                local tick=0
                while (( tick < 14 )); do
                    read -r p_ack _ _ _ < "$state_file" 2>/dev/null || p_ack=0
                    local diff=$(( (p_ack - out_seq) & 65535 ))
                    if (( diff == 0 || diff < 32768 )); then
                        acked=1
                        break
                    fi
                    sleep 0.025
                    tick=$(( tick + 1 ))
                done
                (( acked )) && break
                retry=$(( retry + 1 ))
                log_dbg "uTP: retransmit seq=$out_seq (attempt $retry)"
            done
            (( ! acked )) && break
            out_seq=$(( (out_seq + 1) & 65535 ))
        done
        # Send ST_FIN (type=1)
        local fin_ts fin_h
        fin_ts=$(utp_now_us)
        fin_h=$(utp_hdr_hex 1 "$send_id" "$fin_ts" 0 65536 "$out_seq" "$ack_nr")
        hex_to_bin "$fin_h" >&7 2>/dev/null || true
    ) &
    local wr_pid=$!

    # Reader loop: handles ST_DATA with out-of-order seq_nr reorder buffer + ST_STATE ACKs + LEDBAT delay tracking
    local expected_seq=-1 last_peer_ack=1
    while [[ ! -f "$WORKDIR/stop" ]]; do
        if ! timeout "$READ_TIMEOUT" dd bs=65536 count=1 <&7 > "$pkt_file" 2>/dev/null; then
            break
        fi
        local psz
        psz=$(stat -c %s "$pkt_file" 2>/dev/null || echo 0)
        (( psz < 20 )) && continue
        local hhex
        hhex=$(dd if="$pkt_file" bs=20 count=1 2>/dev/null | bin_to_hex)
        local rtype=$(( (16#${hhex:0:2}) >> 4 ))
        local rts=$(( 16#${hhex:8:8} ))
        local rseq=$(( 16#${hhex:32:4} ))
        local rack=$(( 16#${hhex:36:4} ))

        # Update LEDBAT delay estimate
        ts=$(utp_now_us)
        ts_diff=$(( (ts - rts) & 4294967295 ))
        if (( ts_diff < 2000000000 && ts_diff < base_delay )); then
            base_delay=$ts_diff
        fi

        # Track peer's ACK of our outgoing packets
        local adiff=$(( (rack - last_peer_ack) & 65535 ))
        if (( adiff > 0 && adiff < 32768 )); then
            last_peer_ack=$rack
        fi

        if (( rtype == 0 )); then
            # ST_DATA with reorder buffer!
            if (( expected_seq < 0 )); then
                expected_seq=$rseq
            fi
            local sdiff=$(( (rseq - expected_seq) & 65535 ))
            if (( sdiff == 0 )); then
                # In-order packet: deliver immediately
                if (( psz > 20 )); then
                    dd if="$pkt_file" bs=65536 iflag=skip_bytes skip=20 >&8 2>/dev/null || break
                fi
                ack_nr=$expected_seq
                expected_seq=$(( (expected_seq + 1) & 65535 ))
                # Flush any buffered out-of-order packets that are now contiguous!
                while [[ -f "$rx_dir/$expected_seq" ]]; do
                    cat "$rx_dir/$expected_seq" >&8 2>/dev/null || break 2
                    rm -f "$rx_dir/$expected_seq"
                    ack_nr=$expected_seq
                    expected_seq=$(( (expected_seq + 1) & 65535 ))
                done
            elif (( sdiff < 32768 && sdiff <= 128 )); then
                # Future out-of-order packet: buffer it!
                if (( psz > 20 )); then
                    dd if="$pkt_file" of="$rx_dir/$rseq" bs=65536 iflag=skip_bytes skip=20 2>/dev/null
                else
                    : > "$rx_dir/$rseq"
                fi
                log_dbg "uTP: buffered out-of-order seq=$rseq (waiting for $expected_seq)"
            fi
            # Send ST_STATE ACK for last contiguous seq (ack_nr)
            local ack_h
            ack_h=$(utp_hdr_hex 2 "$send_id" "$ts" "$ts_diff" 65536 "$seq_nr" "$ack_nr")
            hex_to_bin "$ack_h" >&7 2>/dev/null || break
        elif (( rtype == 1 || rtype == 3 )); then
            break
        fi

        printf '%d %d %d %d\n' "$last_peer_ack" "$ts_diff" "$base_delay" "$ack_nr" > "$state_file"
    done

    kill "$wr_pid" 2>/dev/null; wait "$wr_pid" 2>/dev/null
    exec 8>&- 9<&- 2>/dev/null || true
    return 0
}

# MSE/PE Responder Handshake (for incoming --listen connections!)
# $1 = first 20 bytes already read from peer (first 20 bytes of Ya)
# $2 = our 68-byte BitTorrent handshake hex
# Sets CRYPTO_MODE = 1 or 2 and PEER_HS_RESULT = decrypted 68-byte peer BT handshake
PEER_HS_RESULT=""
mse_handshake_responder() {
    local first20_hex="$1" our_hs_hex="$2"
    dh_ensure_session_keypair

    # 1. Read remaining 76 bytes of Ya (total 96 bytes)
    local rest76_hex
    rest76_hex=$(sock_read_raw_hex 76) || return 1
    local ya_hex="${first20_hex}${rest76_hex}"

    # 2. Send Yb (96 bytes) + PadB (0..15 random bytes)
    local padb_len=$(( RANDOM % 16 )) padb_hex=""
    (( padb_len > 0 )) && padb_hex=$(dd if=/dev/urandom bs="$padb_len" count=1 2>/dev/null | bin_to_hex)
    hex_to_bin "${DH_YA_HEX}${padb_hex}" >&4 2>/dev/null || return 1

    # 3. Compute shared secret S = Ya^Xb mod P
    local s_hex
    s_hex=$(dh_modpow "$ya_hex" "$DH_XA_HEX")

    local req1_h req2_h req3_h exp_h2
    req1_h=$(sha1_hex_of_hex "72657131${s_hex}")
    req2_h=$(sha1_hex_of_hex "72657132${INFO_HASH_HEX}")
    req3_h=$(sha1_hex_of_hex "72657133${s_hex}")
    exp_h2=$(hex_xor "$req2_h" "$req3_h")

    # 4. Sync on req1_h (skipping up to 512 bytes of PadA)
    local buf_hex chunk_hex scanned=0 found=0
    buf_hex=$(sock_read_raw_hex 20) || return 1
    while (( scanned <= 520 )); do
        if [[ "${buf_hex: -40}" == "$req1_h" ]]; then found=1; break; fi
        chunk_hex=$(sock_read_raw_hex 1) || return 1
        buf_hex+="$chunk_hex"
        scanned=$(( scanned + 1 ))
    done
    (( ! found )) && return 1

    # 5. Verify HASH2
    local got_h2
    got_h2=$(sock_read_raw_hex 20) || return 1
    [[ "$got_h2" != "$exp_h2" ]] && return 1

    # 6. Init RC4 (Responder: IN = keyA, OUT = keyB!)
    local key_a key_b
    key_a=$(sha1_hex_of_hex "6b657941${s_hex}${INFO_HASH_HEX}")
    key_b=$(sha1_hex_of_hex "6b657942${s_hex}${INFO_HASH_HEX}")
    rc4_init_state IN "$key_a"
    rc4_init_state OUT "$key_b"

    # 7. Decrypt VC(8) + crypto_provide(4) + len(PadC)(2)
    local hdr_raw
    hdr_raw=$(sock_read_raw_hex 14) || return 1
    rc4_crypt_hex IN "$hdr_raw"
    local hdr_dec="$RC4_RESULT"
    [[ "${hdr_dec:0:16}" != "0000000000000000" ]] && return 1
    local crypto_prov=$(( 16#${hdr_dec:16:8} ))
    local padc_len=$(( 16#${hdr_dec:24:4} ))
    if (( padc_len > 0 )); then
        local padc_raw
        padc_raw=$(sock_read_raw_hex "$padc_len") || return 1
        rc4_crypt_hex IN "$padc_raw"
    fi

    # 8. Decrypt len(IA)(2) + IA
    local ialen_raw
    ialen_raw=$(sock_read_raw_hex 2) || return 1
    rc4_crypt_hex IN "$ialen_raw"
    local ia_len=$(( 16#$RC4_RESULT ))
    local ia_dec=""
    if (( ia_len > 0 )); then
        local ia_raw
        ia_raw=$(sock_read_raw_hex "$ia_len") || return 1
        rc4_crypt_hex IN "$ia_raw"
        ia_dec="$RC4_RESULT"
    fi

    # 9. Select crypto (prefer RC4 if offered, else plaintext)
    local sel_val=1
    if (( (crypto_prov & 2) != 0 )); then
        sel_val=2; CRYPTO_MODE=2
    elif (( (crypto_prov & 1) != 0 )); then
        sel_val=1; CRYPTO_MODE=1
    else
        return 1
    fi

    # 10. Send ENCRYPT_OUT(VC(8) + crypto_select(4) + len(PadD)=0)
    rc4_crypt_hex OUT "0000000000000000$(int_to_hex "$sel_val" 4)0000"
    hex_to_bin "$RC4_RESULT" >&4 2>/dev/null || return 1

    # 11. Complete BitTorrent handshake (if IA contained the 68-byte BT handshake)
    if (( ${#ia_dec} >= 136 )); then
        PEER_HS_RESULT="${ia_dec:0:136}"
    else
        sock_read_hex 68 || return 1
        PEER_HS_RESULT="$SOCK_HEX"
    fi
    sock_write_hex "$our_hs_hex" || return 1
    return 0
}

# MSE/PE Initiator Handshake
# In allow/prefer/require modes, offer crypto_provide=0x01 (header encryption + full-speed stream!)
# In rc4 mode, offer crypto_provide=0x02 (full RC4 stream encryption)
mse_handshake_initiator() {
    local ia_hex="$1"
    local crypto_provide="00000001"
    [[ "$ENCRYPT_MODE" == "rc4" ]] && crypto_provide="00000002"

    local pada_len=$(( RANDOM % 16 )) pada_hex=""
    (( pada_len > 0 )) && pada_hex=$(dd if=/dev/urandom bs="$pada_len" count=1 2>/dev/null | bin_to_hex)
    hex_to_bin "${DH_YA_HEX}${pada_hex}" >&4 2>/dev/null || return 1

    local yb_hex
    yb_hex=$(sock_read_raw_hex 96) || return 1
    local s_hex
    s_hex=$(dh_modpow "$yb_hex" "$DH_XA_HEX")

    local req1_h req2_h req3_h hash2 key_a key_b
    req1_h=$(sha1_hex_of_hex "72657131${s_hex}")
    req2_h=$(sha1_hex_of_hex "72657132${INFO_HASH_HEX}")
    req3_h=$(sha1_hex_of_hex "72657133${s_hex}")
    hash2=$(hex_xor "$req2_h" "$req3_h")

    key_a=$(sha1_hex_of_hex "6b657941${s_hex}${INFO_HASH_HEX}")
    key_b=$(sha1_hex_of_hex "6b657942${s_hex}${INFO_HASH_HEX}")

    rc4_init_state OUT "$key_a"
    rc4_init_state IN "$key_b"

    local ia_len=$(( ${#ia_hex} / 2 ))
    local enc_part_plain="0000000000000000${crypto_provide}0000$(int_to_hex "$ia_len" 2)${ia_hex}"
    rc4_crypt_hex OUT "$enc_part_plain"
    hex_to_bin "${req1_h}${hash2}${RC4_RESULT}" >&4 2>/dev/null || return 1

    rc4_crypt_hex IN "0000000000000000"
    local expected_enc_vc="$RC4_RESULT"
    local buf_hex chunk_hex scanned=0 found=0
    buf_hex=$(sock_read_raw_hex 8) || return 1
    while (( scanned <= 520 )); do
        if [[ "${buf_hex: -16}" == "$expected_enc_vc" ]]; then found=1; break; fi
        chunk_hex=$(sock_read_raw_hex 1) || return 1
        buf_hex+="$chunk_hex"
        scanned=$(( scanned + 1 ))
    done
    (( ! found )) && return 1

    local sel_raw
    sel_raw=$(sock_read_raw_hex 6) || return 1
    rc4_crypt_hex IN "$sel_raw"
    local sel_hex="$RC4_RESULT"
    local crypto_sel=$(( 16#${sel_hex:0:8} ))
    local padd_len=$(( 16#${sel_hex:8:4} ))
    if (( padd_len > 0 )); then
        local padd_raw
        padd_raw=$(sock_read_raw_hex "$padd_len") || return 1
        rc4_crypt_hex IN "$padd_raw"
    fi

    if (( crypto_sel == 2 )); then CRYPTO_MODE=2
    elif (( crypto_sel == 1 )) && [[ "$ENCRYPT_MODE" != "rc4" ]]; then CRYPTO_MODE=1
    else return 1; fi
    return 0
}

# Block-level multi-peer chunk claiming + Rarest-First + Endgame!
# For pieces >= 128 KiB (8+ blocks), multiple peers share the same piece via 64 KiB (4-block) chunks!
IN_ENDGAME=0
CLAIMED_CHUNK=-1
CLAIMED_CHUNK_START=0
CLAIMED_CHUNK_END=0
SHARED_PIECE_DIR=""

piece_chunk_blocks() {
    if (( PIECE_LENGTH >= 4194304 )); then printf '64'    # 1 MiB chunks for 4-32 MiB pieces
    elif (( PIECE_LENGTH >= 1048576 )); then printf '32'  # 512 KiB chunks for 1-2 MiB pieces
    else printf '16'; fi                                  # 256 KiB chunks for 128-512 KiB pieces
}

claim_next_piece() {
    IN_ENDGAME=0
    CLAIMED_CHUNK=-1
    SHARED_PIECE_DIR=""

    local idx p_len num_blks num_chunks ci cblks
    cblks=$(piece_chunk_blocks)
    local seq_now=$SEQUENTIAL
    [[ -f "$WORKDIR/sequential" ]] && read -r seq_now < "$WORKDIR/sequential" 2>/dev/null || true

    # Step 1: First try to help finish an ALREADY-OPEN shared piece (only if ready & not in solo fallback!)
    if (( PIECE_LENGTH >= 131072 )); then
        local wdir w_idx
        for wdir in "$WORKDIR"/pieces/wip/*; do
            [[ -d "$wdir" && -f "$wdir/ready" ]] || continue
            w_idx="${wdir##*/}"
            [[ -f "$WORKDIR/pieces/have/$w_idx" || -f "$WORKDIR/pieces/solo/$w_idx" ]] && continue
            [[ -n "${PEER_HAS[$w_idx]:-}" ]] || continue
            is_piece_wanted "$w_idx" || continue

            p_len=$(piece_size "$w_idx")
            num_blks=$(( (p_len + BLOCK_SIZE - 1) / BLOCK_SIZE ))
            num_chunks=$(( (num_blks + cblks - 1) / cblks ))
            for (( ci = 0; ci < num_chunks; ci++ )); do
                [[ -f "$wdir/cdone/$ci" ]] && continue
                if mkdir "$wdir/clock/$ci" 2>/dev/null; then
                    printf '%s %s\n' "$BASHPID" "${EPOCHSECONDS:-0}" > "$wdir/clock/$ci/owner"
                    CLAIMED_PIECE="$w_idx"
                    CLAIMED_CHUNK="$ci"
                    SHARED_PIECE_DIR="$wdir"
                    CLAIMED_CHUNK_START=$(( ci * cblks * BLOCK_SIZE ))
                    CLAIMED_CHUNK_END=$(( CLAIMED_CHUNK_START + cblks * BLOCK_SIZE ))
                    (( CLAIMED_CHUNK_END > p_len )) && CLAIMED_CHUNK_END=$p_len
                    return 0
                fi
            done
        done
    fi

    # Step 2: Collect unstarted candidate pieces (Priority-aware Rarest-First or Sequential)
    local has_prio_dir=0
    [[ -d "$WORKDIR/pieces/prio" ]] && has_prio_dir=1
    local -a unlocked=()
    local -a locked=()
    local max_pr=0 pr
    for (( idx = 0; idx < NUM_PIECES; idx++ )); do
        is_piece_wanted "$idx" || continue
        [[ -n "${PEER_HAS[$idx]:-}" ]] || continue
        [[ -f "$WORKDIR/pieces/have/$idx" ]] && continue
        if [[ -d "$WORKDIR/pieces/lock/$idx" || -d "$WORKDIR/pieces/wip/$idx" ]]; then
            locked+=("$idx")
        else
            if (( has_prio_dir )); then
                pr=2
                [[ -f "$WORKDIR/pieces/prio/$idx" ]] && read -r pr < "$WORKDIR/pieces/prio/$idx" 2>/dev/null || pr=2
                if (( pr > max_pr )); then
                    max_pr=$pr; unlocked=("$idx")
                elif (( pr == max_pr )); then
                    unlocked+=("$idx")
                fi
            else
                unlocked+=("$idx")
                (( seq_now )) && break
            fi
        fi
    done

    if (( ${#unlocked[@]} > 0 )); then
        local pick
        if (( seq_now )); then
            pick="${unlocked[0]}"
        else
            declare -A freq=()
            local af p
            for af in "$WORKDIR"/peers/avail/*; do
                [[ -f "$af" ]] || continue
                while IFS= read -r p; do
                    [[ -n "$p" ]] && freq["$p"]=$(( ${freq[$p]:-0} + 1 ))
                done < "$af"
            done
            local min_f=999999 f
            local -a rarest=()
            for p in "${unlocked[@]}"; do
                f=${freq[$p]:-1}
                if (( f < min_f )); then min_f=$f; rarest=("$p")
                elif (( f == min_f )); then rarest+=("$p"); fi
            done
            pick="${rarest[$(( RANDOM % ${#rarest[@]} ))]}"
        fi

        if (( PIECE_LENGTH >= 131072 )) && [[ ! -f "$WORKDIR/pieces/solo/$pick" ]]; then
            # Open a new shared piece in /dev/shm ($WORKDIR/pieces/wip/$pick) and publish ready AFTER truncate!
            local wdir="$WORKDIR/pieces/wip/$pick"
            if mkdir "$wdir" 2>/dev/null; then
                mkdir -p "$wdir/clock" "$wdir/cdone" "$wdir/bdone" "$wdir/bpeer"
                p_len=$(piece_size "$pick")
                truncate -s "$p_len" "$wdir/data.bin"
                if mkdir "$wdir/clock/0" 2>/dev/null; then
                    printf '%s %s\n' "$BASHPID" "${EPOCHSECONDS:-0}" > "$wdir/clock/0/owner"
                    : > "$wdir/ready"
                    CLAIMED_PIECE="$pick"
                    CLAIMED_CHUNK=0
                    SHARED_PIECE_DIR="$wdir"
                    CLAIMED_CHUNK_START=0
                    CLAIMED_CHUNK_END=$(( cblks * BLOCK_SIZE ))
                    (( CLAIMED_CHUNK_END > p_len )) && CLAIMED_CHUNK_END=$p_len
                    return 0
                fi
            fi
        else
            if mkdir "$WORKDIR/pieces/lock/$pick" 2>/dev/null; then
                printf '%s %s\n' "$BASHPID" "${EPOCHSECONDS:-0}" > "$WORKDIR/pieces/lock/$pick/owner"
                CLAIMED_PIECE="$pick"
                p_len=$(piece_size "$pick")
                CLAIMED_CHUNK_START=0
                CLAIMED_CHUNK_END=$p_len
                return 0
            fi
        fi
        return 1
    fi

    # Step 3: Endgame Mode — race remaining locked pieces!
    if (( ${#locked[@]} > 0 )); then
        IN_ENDGAME=1
        CLAIMED_PIECE="${locked[$(( RANDOM % ${#locked[@]} ))]}"
        p_len=$(piece_size "$CLAIMED_PIECE")
        CLAIMED_CHUNK_START=0
        CLAIMED_CHUNK_END=$p_len
        log_dbg "Endgame mode: racing piece #$CLAIMED_PIECE"
        return 0
    fi
    return 1
}

release_piece_lock() {
    local idx="$1"
    (( IN_ENDGAME )) && return 0
    if [[ -n "$SHARED_PIECE_DIR" && "$CLAIMED_CHUNK" -ge 0 ]]; then
        rm -rf "$SHARED_PIECE_DIR/clock/$CLAIMED_CHUNK" 2>/dev/null || true
    elif [[ -n "$idx" && "$idx" != "-1" ]]; then
        rm -rf "$WORKDIR/pieces/lock/$idx" 2>/dev/null || true
    fi
}

# Rate limiter helper (pure bash + sleep)
throttle_bytes() {
    local bytes="$1" limit_kbs="$2" active_cnt="$3"
    (( limit_kbs <= 0 || bytes <= 0 )) && return 0
    (( active_cnt < 1 )) && active_cnt=1
    local per_peer_bps=$(( limit_kbs * 1024 / active_cnt ))
    (( per_peer_bps < 1024 )) && per_peer_bps=1024
    local ms=$(( bytes * 1000 / per_peer_bps ))
    if (( ms >= 10 )); then
        local sec=$(( ms / 1000 )) rem=$(( ms % 1000 ))
        sleep "$(printf '%d.%03d' "$sec" "$rem")" 2>/dev/null || true
    fi
}

# Peer worker: handles BOTH Magnet Metadata Fetch (BEP 9) AND Full Download/Seed
peer_worker() {
    local peer="$1"
    local metadata_only="${2:-0}" # 1 = only fetch ut_metadata for magnet link
    local is_incoming="${3:-0}"   # 1 = stdin/stdout socket from socat TCP-LISTEN
    local ip port
    if [[ "$peer" == \[*\]* ]]; then
        ip="${peer#\[}"; ip="${ip%%\]*}"
        port="${peer##*\]:}"
    else
        ip="${peer%:*}"
        port="${peer##*:}"
    fi
    local tag="${ip//:/_}_${port}"
    local active_file="$WORKDIR/peers/active/$tag"
    local avail_file="$WORKDIR/peers/avail/$tag"
    local info_file="$WORKDIR/peers/info/$tag"
    local my_pid=$BASHPID
    local dl_stat="$WORKDIR/stats/dl_$my_pid"
    local ul_stat="$WORKDIR/stats/ul_$my_pid"
    local hb_file="$WORKDIR/stats/hb_$my_pid"
    local dl_bytes=0 ul_bytes=0
    local CLAIMED_PIECE=-1
    local piece_tmp="$WORKDIR/tmp_piece_${my_pid}.bin"
    local blk_tmp="$WORKDIR/tmp_blk_${my_pid}.bin"
    local utp_in_fifo="$WORKDIR/utp_in_${my_pid}.fifo"
    local utp_out_fifo="$WORKDIR/utp_out_${my_pid}.fifo"
    local utp_ready="$WORKDIR/utp_rdy_${my_pid}"
    local utp_pid=""
    local proxy_pid=""
    local hb_pid=""
    local CRYPTO_MODE=0
    local peer_is_seeder=0 we_are_seeder=0

    # Peer addresses are untrusted (tracker dict peers, magnet x.pe)
    if (( ! is_incoming )) && ! valid_endpoint "$ip" "$port"; then
        log_dbg "Rejected peer address: $ip"
        return 1
    fi

    # Check IP filter & auto-ban before connecting
    if ip_is_blocked "$ip"; then
        log_dbg "Blocked peer $ip (ban/ipfilter)"
        return 1
    fi

    cleanup_worker() {
        release_piece_lock "$CLAIMED_PIECE"
        # Put disconnected outbound peers into cooldown to avoid reconnect storms!
        # Seed-to-seed disconnects get a 10-minute cooldown so we stop hammering other seeders.
        if (( ! is_incoming )) && [[ -d "$WORKDIR/peers/cooldown" ]]; then
            local cd_dur=30
            if (( we_are_seeder && peer_is_seeder )); then
                cd_dur=600
            elif [[ ! -f "$info_file" ]] || (( dl_bytes == 0 && ul_bytes == 0 )); then
                cd_dur=90
            fi
            printf '%d %d\n' "${EPOCHSECONDS:-0}" "$cd_dur" > "$WORKDIR/peers/cooldown/$tag" 2>/dev/null || true
        fi
        [[ -n "$hb_pid" ]] && kill_tree "$hb_pid" KILL
        [[ -n "$utp_pid" ]] && kill_tree "$utp_pid" KILL
        [[ -n "$proxy_pid" ]] && kill_tree "$proxy_pid" KILL
        rm -f "$piece_tmp" "$blk_tmp" "$WORKDIR/mlen_${my_pid}.bin" "$active_file" "$avail_file" "$info_file" "$hb_file" "$utp_in_fifo" "$utp_out_fifo" "$utp_ready" 2>/dev/null || true
        exec 3<&- 4>&- 2>/dev/null || true
    }
    # Leave with "exit", not "return", below: the trap needs these locals alive
    trap cleanup_worker EXIT

    printf '%d %d\n' "$my_pid" "${EPOCHSECONDS:-0}" > "$active_file"
    printf '0\n' > "$dl_stat"
    printf '0\n' > "$ul_stat"
    printf '%d %d\n' "${EPOCHSECONDS:-0}" "$(( READ_TIMEOUT + 15 ))" > "$hb_file"

    # Single lightweight stall-watchdog per peer (0 forks per block; respects idle/seeding timeout!)
    (
        exec </dev/null >/dev/null 2>&1
        while kill -0 "$my_pid" 2>/dev/null && [[ ! -f "$WORKDIR/stop" ]]; do
            sleep "$READ_TIMEOUT"
            local last_hb=0 max_idle=$(( READ_TIMEOUT + 15 )) now_s=${EPOCHSECONDS:-0}
            read -r last_hb max_idle < "$hb_file" 2>/dev/null || { last_hb=0; max_idle=30; }
            (( max_idle < 20 )) && max_idle=20
            if (( now_s - last_hb >= max_idle )); then
                kill_tree "$my_pid" KILL
                break
            fi
        done
    ) &
    hb_pid=$!

    connect_utp() {
        mkfifo "$utp_in_fifo" "$utp_out_fifo" 2>/dev/null || return 1
        utp_bridge_worker "$ip" "$port" "$utp_in_fifo" "$utp_out_fifo" "$utp_ready" &
        utp_pid=$!
        local w=0
        while [[ ! -f "$utp_ready" ]] && kill -0 "$utp_pid" 2>/dev/null && (( w < 40 )); do
            sleep 0.1; w=$(( w + 1 ))
        done
        if [[ ! -f "$utp_ready" ]]; then
            kill "$utp_pid" 2>/dev/null; utp_pid=""
            rm -f "$utp_in_fifo" "$utp_out_fifo" "$utp_ready"
            return 1
        fi
        exec 3<"$utp_in_fifo" 4>"$utp_out_fifo"
        return 0
    }

    connect_tcp() {
        # Try uTP first if --utp-only
        if (( UTP_ONLY )); then
            connect_utp
            return $?
        fi
        # Route via SOCKS5 / HTTP proxy or --interface (VPN kill-switch) using socat
        if [[ -n "$PROXY_URL" || -n "$BIND_IFACE" ]]; then
            if (( ! HAS_SOCAT )); then
                log_err "--proxy/--interface requires socat"; return 1
            fi
            local socat_target="" bind_opt=""
            [[ -n "$BIND_IFACE" ]] && bind_opt=",so-bindtodevice=${BIND_IFACE}"
            if [[ "$PROXY_URL" == socks5://* ]]; then
                local pr="${PROXY_URL#socks5://}"
                socat_target="SOCKS5-CONNECT:${pr}:${ip}:${port}${bind_opt}"
            elif [[ "$PROXY_URL" == http://* ]]; then
                local pr="${PROXY_URL#http://}"
                local ph="${pr%:*}" pp="${pr##*:}"
                [[ "$ph" == "$pp" ]] && pp=8080
                socat_target="PROXY:${ph}:${ip}:${port},proxyport=${pp}${bind_opt}"
            else
                socat_target="TCP:${ip}:${port}${bind_opt}"
            fi
            coproc SOCAT_PEER { socat STDIO "$socat_target" 2>/dev/null; }
            proxy_pid=$SOCAT_PEER_PID
            exec 3<&"${SOCAT_PEER[0]}" 4>&"${SOCAT_PEER[1]}"
            return 0
        fi
        # Direct TCP via pure Bash /dev/tcp (redirect stderr BEFORE /dev/tcp so Bash never prints connect errors!)
        ( sleep "$CONNECT_TIMEOUT"; kill -TERM "$my_pid" 2>/dev/null ) &
        local wd_pid=$!
        if ! { exec 3<>"/dev/tcp/$ip/$port"; } 2>/dev/null; then
            kill "$wd_pid" 2>/dev/null; wait "$wd_pid" 2>/dev/null
            if (( ENABLE_UTP )); then
                connect_utp && return 0
            fi
            return 1
        fi
        exec 4>&3
        kill "$wd_pid" 2>/dev/null; wait "$wd_pid" 2>/dev/null
        return 0
    }

    # Reserved bytes: byte5 |= 0x10 (BEP 10 Ext), byte7 |= 0x04 (BEP 6 Fast) | (0x10 if v2/hybrid)
    local b7="04"
    [[ "$TORRENT_VERSION" != "1" ]] && b7="14"
    local reserved="00000000001000${b7}"
    local hs_hex="13426974546f7272656e742070726f746f636f6c${reserved}${INFO_HASH_HEX}${PEER_ID_HEX}"

    if (( is_incoming )); then
        # Incoming connection via socat: auto-detect Plaintext vs MSE/PE Encrypted Responder!
        exec 3<&0 4>&1 >/dev/null
        local peer_hs=""
        # --encrypt require/rc4: refuse plaintext (the mux only ever pre-reads plaintext)
        local plain_ok=1
        [[ "$ENCRYPT_MODE" == "require" || "$ENCRYPT_MODE" == "rc4" ]] && plain_ok=0
        if [[ -n "$PRE_READ_PEER_HS" ]]; then
            (( plain_ok )) || exit 1
            # Handshake was already read by --_incoming-mux router
            peer_hs="$PRE_READ_PEER_HS"
            hex_to_bin "$hs_hex" >&4 2>/dev/null || exit 1
        else
            local first20
            first20=$(sock_read_raw_hex 20) || exit 1
            if [[ "$first20" == "13426974546f7272656e742070726f746f636f6c" ]]; then
                (( plain_ok )) || exit 1
                local rest48
                rest48=$(sock_read_raw_hex 48) || exit 1
                peer_hs="${first20}${rest48}"
                [[ "${peer_hs:56:40}" != "$INFO_HASH_HEX" ]] && exit 1
                hex_to_bin "$hs_hex" >&4 2>/dev/null || exit 1
            else
                # Incoming MSE/PE encrypted handshake!
                mse_handshake_responder "$first20" "$hs_hex" || exit 1
                peer_hs="$PEER_HS_RESULT"
                [[ "${peer_hs:0:40}" != "13426974546f7272656e742070726f746f636f6c" ]] && exit 1
                [[ "${peer_hs:56:40}" != "$INFO_HASH_HEX" ]] && exit 1
                log_dbg "Incoming MSE/PE session established with $peer (mode=$CRYPTO_MODE)"
            fi
        fi
    else
        local handshook=0 peer_hs=""
        if [[ "$ENCRYPT_MODE" == "prefer" || "$ENCRYPT_MODE" == "require" || "$ENCRYPT_MODE" == "rc4" ]]; then
            if connect_tcp && mse_handshake_initiator "$hs_hex" && sock_read_hex 68; then
                peer_hs="$SOCK_HEX"
                if [[ "${peer_hs:0:40}" == "13426974546f7272656e742070726f746f636f6c" && "${peer_hs:56:40}" == "$INFO_HASH_HEX" ]]; then
                    handshook=1
                    log_dbg "MSE/PE session with $peer (mode=$CRYPTO_MODE)"
                fi
            fi
            if (( ! handshook )); then
                exec 3<&- 4>&- 2>/dev/null || true
                if [[ "$ENCRYPT_MODE" == "require" || "$ENCRYPT_MODE" == "rc4" ]]; then exit 1; fi
                CRYPTO_MODE=0
            fi
        fi

        if (( ! handshook )); then
            # Try fast plaintext first (for 'off', 'allow', or 'prefer' fallback)
            if connect_tcp && hex_to_bin "$hs_hex" >&4 2>/dev/null && sock_read_hex 68; then
                peer_hs="$SOCK_HEX"
                if [[ "${peer_hs:0:40}" == "13426974546f7272656e742070726f746f636f6c" && "${peer_hs:56:40}" == "$INFO_HASH_HEX" ]]; then
                    handshook=1
                fi
            fi
            # In 'allow' mode (default): if peer rejected plaintext, auto-fallback to MSE/PE encryption!
            if (( ! handshook )) && [[ "$ENCRYPT_MODE" == "allow" ]]; then
                exec 3<&- 4>&- 2>/dev/null || true
                dh_ensure_session_keypair
                if connect_tcp && mse_handshake_initiator "$hs_hex" && sock_read_hex 68; then
                    peer_hs="$SOCK_HEX"
                    if [[ "${peer_hs:0:40}" == "13426974546f7272656e742070726f746f636f6c" && "${peer_hs:56:40}" == "$INFO_HASH_HEX" ]]; then
                        handshook=1
                        log_dbg "Auto-fallback MSE/PE session with $peer (mode=$CRYPTO_MODE)"
                    fi
                fi
            fi
        fi
        (( ! handshook )) && exit 1
    fi

    local peer_b5=$(( 16#${peer_hs:50:2} ))
    local peer_b7=$(( 16#${peer_hs:54:2} ))
    local peer_ext=$(( (peer_b5 & 16) != 0 ))
    local peer_fast=$(( (peer_b7 & 4) != 0 ))
    local peer_v2=$(( (peer_b7 & 16) != 0 ))
    local peer_client
    peer_client=$(decode_peer_client "${peer_hs:96:40}")
    local used_utp=0
    [[ -n "$utp_pid" ]] && used_utp=1

    # Send BEP 10 Extended Handshake if peer supports it
    (( peer_ext )) && { sock_send_ext_handshake || exit 1; }

    # BEP 52 active HASH_REQUEST client: for v2 magnets missing piece layers, request piece-layer hashes!
    if (( ! metadata_only && peer_v2 )) && [[ "$TORRENT_VERSION" == "2" ]]; then
        local _v2_pl=0 _v2_b=$(( PIECE_LENGTH / BLOCK_SIZE ))
        while (( _v2_b > 1 )); do _v2_b=$(( _v2_b / 2 )); _v2_pl=$(( _v2_pl + 1 )); done
        local _fi _froot _fpcs _req_len
        for (( _fi = 0; _fi < NUM_FILES; _fi++ )); do
            _froot="${FILE_V2_ROOTS[_fi]:-}"
            [[ -z "$_froot" ]] && continue
            (( FILE_LENGTHS[_fi] <= PIECE_LENGTH )) && continue
            [[ -f "$WORKDIR/v2_layers/$_froot" ]] && continue
            # Check if first piece of this file lacks a hash
            _fpcs=$(( (FILE_LENGTHS[_fi] + PIECE_LENGTH - 1) / PIECE_LENGTH ))
            _req_len=2
            while (( _req_len < _fpcs && _req_len < 512 )); do _req_len=$(( _req_len * 2 )); done
            sock_send_msg 21 "${_froot}$(int_to_hex "$_v2_pl" 4)00000000$(int_to_hex "$_req_len" 4)00000000" 2>/dev/null || true
            log_dbg "BEP 52: sent piece-layer HASH_REQUEST for ${_froot:0:12} (layer=$_v2_pl len=$_req_len)"
        done
    fi

    # Send BITFIELD / HAVE_ALL / HAVE_NONE (skip if metadata_only or super-seeding)
    declare -A SENT_HAVE=()
    local init_have_now=0
    if (( ! metadata_only && ! SUPER_SEED )); then
        init_have_now=$(ls -1 "$WORKDIR/pieces/have" 2>/dev/null | wc -l)
        if (( peer_fast && init_have_now == NUM_PIECES && NUM_PIECES > 0 )); then
            we_are_seeder=1
            sock_send_msg 14 "" || exit 1 # HAVE_ALL
            local _hi
            for (( _hi = 0; _hi < NUM_PIECES; _hi++ )); do SENT_HAVE["$_hi"]=1; done
        elif (( peer_fast && init_have_now == 0 )); then
            sock_send_msg 15 "" || exit 1 # HAVE_NONE
        elif (( init_have_now > 0 )); then
            (( NUM_PIECES > 0 && init_have_now >= NUM_PIECES )) && we_are_seeder=1
            local my_bf _hf
            my_bf=$(build_our_bitfield_hex)
            sock_send_msg 5 "$my_bf" || exit 1
            for _hf in "$WORKDIR"/pieces/have/*; do
                [[ -f "$_hf" ]] && SENT_HAVE["${_hf##*/}"]=1
            done
        fi
    fi

    declare -A PEER_HAS=()
    declare -A V2_BLK_EXP=()
    declare -A GOT_BLKS=()
    local peer_choking=1 am_interested=0 peer_interested=0 am_choking=1
    # Optimistic unchoke when we already have pieces to share & upload slots available!
    if (( ! metadata_only && init_have_now > 0 )); then
        local _eff_mu="$MAX_UPLOADS"
        [[ -f "$WORKDIR/max_uploads" ]] && read -r _eff_mu < "$WORKDIR/max_uploads" 2>/dev/null || true
        local _cur_u=0
        (( _eff_mu > 0 )) && _cur_u=$(ls -1 "$WORKDIR/peers/unchoke" 2>/dev/null | wc -l)
        if (( _eff_mu == 0 || _cur_u < _eff_mu )); then
            : > "$WORKDIR/peers/unchoke/$tag" 2>/dev/null || true
            sock_send_msg 1 "" || exit 1
            am_choking=0
        fi
    fi
    local peer_ut_metadata=0 peer_ut_pex=0 peer_meta_size=0
    local cur_piece_len=0 next_req_off=0 in_flight=0 received_bytes=0 chunk_target_bytes=0
    local cur_pipeline=16 peer_bps=0 win_bytes=0 win_ms peer_ul_bps=0 ul_win_bytes=0 ul_win_ms conn_ts=${EPOCHSECONDS:-0}
    win_ms=$(now_ms)
    ul_win_ms=$win_ms
    local -a inflight_offs=() inflight_lens=()
    local last_activity last_pex_ts last_have_sync super_seed_idx=0
    last_activity=${EPOCHSECONDS:-0}
    last_pex_ts=$last_activity
    last_have_sync=$last_activity

    flush_peer_info() {
        local fl=""
        if (( am_interested )); then
            (( ! peer_choking )) && fl+="D" || fl+="d"
        fi
        if (( peer_interested )); then
            (( ! am_choking )) && fl+="U" || fl+="u"
        fi
        (( CRYPTO_MODE == 2 )) && fl+="E"
        (( CRYPTO_MODE == 1 )) && fl+="e"
        (( is_incoming )) && fl+="I"
        (( peer_fast )) && fl+="H"
        (( peer_ext )) && fl+="X"
        (( used_utp )) && fl+="P"
        local pc_cnt=${#PEER_HAS[@]}
        (( NUM_PIECES > 0 && pc_cnt >= NUM_PIECES )) && fl+="S"
        [[ -z "$fl" ]] && fl="-"
        printf '%s|%s|%s|%d|%d|%d|%d|%d|%d|%d\n' "$peer" "${peer_client//|/ }" "$fl" \
            "$dl_bytes" "$ul_bytes" "$pc_cnt" "$peer_bps" "$conn_ts" "$my_pid" "$peer_ul_bps" > "$info_file" 2>/dev/null || true
    }

    flush_avail() {
        printf '%s\n' "${!PEER_HAS[@]}" > "$avail_file" 2>/dev/null || true
        flush_peer_info
    }
    flush_peer_info

    cancel_inflight() {
        local ci
        for (( ci = 0; ci < ${#inflight_offs[@]}; ci++ )); do
            sock_send_msg 8 "$(int_to_hex "$CLAIMED_PIECE" 4)$(int_to_hex "${inflight_offs[ci]}" 4)$(int_to_hex "${inflight_lens[ci]}" 4)" 2>/dev/null || true
        done
        inflight_offs=(); inflight_lens=(); in_flight=0
    }

    queue_requests() {
        (( metadata_only || peer_choking || CLAIMED_PIECE < 0 )) && return 0
        # Check if another worker already finished this piece!
        if [[ -f "$WORKDIR/pieces/have/$CLAIMED_PIECE" ]]; then
            cancel_inflight
            release_piece_lock "$CLAIMED_PIECE"
            CLAIMED_PIECE=-1
            maybe_start_piece || return 1
            return 0
        fi
        # Batch pipelined REQUEST messages using adaptive cur_pipeline (4..96 blocks in flight!)
        local batch_hex="" req_pkt blen
        while (( in_flight < cur_pipeline && next_req_off < CLAIMED_CHUNK_END )); do
            blen=$(( CLAIMED_CHUNK_END - next_req_off ))
            (( blen > BLOCK_SIZE )) && blen=$BLOCK_SIZE
            printf -v req_pkt '0000000d06%08x%08x%08x' "$CLAIMED_PIECE" "$next_req_off" "$blen"
            batch_hex+="$req_pkt"
            inflight_offs+=("$next_req_off")
            inflight_lens+=("$blen")
            next_req_off=$(( next_req_off + blen ))
            in_flight=$(( in_flight + 1 ))
        done
        if [[ -n "$batch_hex" ]]; then
            sock_write_hex "$batch_hex" || return 1
        fi
        return 0
    }

    maybe_start_piece() {
        (( metadata_only || CLAIMED_PIECE >= 0 )) && return 0
        if claim_next_piece; then
            cur_piece_len=$(piece_size "$CLAIMED_PIECE")
            next_req_off=$CLAIMED_CHUNK_START
            chunk_target_bytes=$(( CLAIMED_CHUNK_END - CLAIMED_CHUNK_START ))
            in_flight=0; received_bytes=0
            inflight_offs=(); inflight_lens=()
            GOT_BLKS=()
            if [[ -z "$SHARED_PIECE_DIR" ]]; then
                rm -f "$piece_tmp"
                truncate -s "$cur_piece_len" "$piece_tmp"
            fi
            if (( ! am_interested )); then
                sock_send_msg 2 "" || return 1
                am_interested=1
            fi
            # BEP 52: actively request layer-0 (16 KiB block) hashes for instant per-block verification!
            if (( peer_v2 )) && [[ "$TORRENT_VERSION" == "2" ]]; then
                local _poff="${PIECE_V2_OFFSET[$CLAIMED_PIECE]:-0}" _fi _froot="" _foff=0
                for (( _fi = 0; _fi < NUM_FILES; _fi++ )); do
                    if (( _poff >= FILE_OFFSETS[_fi] && _poff < FILE_OFFSETS[_fi] + FILE_LENGTHS[_fi] )); then
                        _froot="${FILE_V2_ROOTS[_fi]:-}"; _foff="${FILE_OFFSETS[_fi]}"; break
                    fi
                done
                if [[ -n "$_froot" ]]; then
                    local _bpp=$(( PIECE_LENGTH / BLOCK_SIZE ))
                    local _bidx=$(( (_poff - _foff) / BLOCK_SIZE ))
                    local _blen=$_bpp; (( _blen > 512 )) && _blen=512
                    if [[ -z "${V2_BLK_EXP[${CLAIMED_PIECE}_0]:-}" ]]; then
                        sock_send_msg 21 "${_froot}00000000$(int_to_hex "$_bidx" 4)$(int_to_hex "$_blen" 4)00000000" 2>/dev/null || true
                    fi
                fi
            fi
            queue_requests || return 1
        elif (( am_interested )); then
            sock_send_msg 3 "" || return 1
            am_interested=0
        fi
        return 0
    }

    # Super-seeding (BEP 16): offer 1 piece at a time
    if (( ! metadata_only && SUPER_SEED && NUM_PIECES > 0 )); then
        super_seed_idx=$(( RANDOM % NUM_PIECES ))
        [[ -f "$WORKDIR/pieces/have/$super_seed_idx" ]] && sock_send_msg 4 "$(int_to_hex "$super_seed_idx" 4)" 2>/dev/null || true
    fi

    while [[ ! -f "$WORKDIR/stop" ]]; do
        (( metadata_only )) && [[ -f "$WORKDIR/magnet_ready" ]] && break
        while [[ -f "$WORKDIR/paused" && ! -f "$WORKDIR/stop" ]]; do
            printf '%d 95\n' "${EPOCHSECONDS:-0}" > "$hb_file" 2>/dev/null || true
            sleep 0.5
        done
        [[ -f "$WORKDIR/stop" ]] && break

        # Periodic PEX send (BEP 11) — zero-fork $EPOCHSECONDS!
        local now=${EPOCHSECONDS:-$(date +%s)}
        if (( ENABLE_PEX && peer_ut_pex > 0 && now - last_pex_ts >= 45 && ! TORRENT_PRIVATE )); then
            local pex_hex="" p_line p_ip p_pt b1 b2 b3 b4 pcnt=0
            while IFS= read -r p_line; do
                [[ -z "$p_line" || "$p_line" == "$peer" ]] && continue
                p_ip="${p_line%:*}"; p_pt="${p_line##*:}"
                if [[ "$p_ip" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
                    printf -v pex_hex '%s%02x%02x%02x%02x%04x' "$pex_hex" \
                        "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "$p_pt"
                    pcnt=$(( pcnt + 1 ))
                    (( pcnt >= 25 )) && break
                fi
            done < "$WORKDIR/peers/known"
            if (( pcnt > 0 )); then
                local pex_len=$(( pcnt * 6 ))
                local pex_msg="$(str_to_hex "d5:added${pex_len}:")${pex_hex}65"
                sock_send_msg 20 "$(int_to_hex "$peer_ut_pex" 1)${pex_msg}" 2>/dev/null || true
            fi
            last_pex_ts=$now
        fi

        # Periodic HAVE broadcast (so connected leechers learn about newly downloaded pieces!)
        if (( ! metadata_only && ! SUPER_SEED && now - last_have_sync >= 4 )); then
            local _hf _hi _hcnt=0
            for _hf in "$WORKDIR"/pieces/have/*; do
                [[ -f "$_hf" ]] || continue
                _hi="${_hf##*/}"
                if [[ -z "${SENT_HAVE[$_hi]:-}" ]]; then
                    sock_send_msg 4 "$(int_to_hex "$_hi" 4)" 2>/dev/null || break
                    SENT_HAVE["$_hi"]=1
                    _hcnt=$(( _hcnt + 1 ))
                    (( _hcnt >= 32 )) && break
                fi
            done
            if (( _hcnt > 0 && am_choking )); then
                local _mu="$MAX_UPLOADS"
                [[ -f "$WORKDIR/max_uploads" ]] && read -r _mu < "$WORKDIR/max_uploads" 2>/dev/null || true
                if (( _mu == 0 )) || [[ -f "$WORKDIR/peers/unchoke/$tag" ]]; then
                    sock_send_msg 1 "" 2>/dev/null || true
                    am_choking=0
                fi
            fi
            # Enforce Tit-for-Tat upload slot allocation from coordinator
            if (( ! metadata_only )); then
                local _mu="$MAX_UPLOADS"
                [[ -f "$WORKDIR/max_uploads" ]] && read -r _mu < "$WORKDIR/max_uploads" 2>/dev/null || true
                if (( _mu > 0 )); then
                    if [[ -f "$WORKDIR/peers/unchoke/$tag" ]]; then
                        if (( am_choking && peer_interested )); then
                            sock_send_msg 1 "" 2>/dev/null || true
                            am_choking=0
                            flush_peer_info
                        fi
                    elif (( ! am_choking && peer_interested )); then
                        sock_send_msg 0 "" 2>/dev/null || true
                        am_choking=1
                        peer_ul_bps=0
                        flush_peer_info
                    fi
                fi
            fi
            # If both us and peer are 100% seeders, disconnect to free slot for leechers!
            (( NUM_PIECES > 0 && ${#SENT_HAVE[@]} >= NUM_PIECES )) && we_are_seeder=1
            (( NUM_PIECES > 0 && ${#PEER_HAS[@]} >= NUM_PIECES )) && peer_is_seeder=1
            if (( we_are_seeder && peer_is_seeder )); then
                break
            fi
            last_have_sync=$now
        fi

        local _seed_on="$SEED_AFTER"
        [[ -f "$WORKDIR/seed_mode" ]] && read -r _seed_on < "$WORKDIR/seed_mode" 2>/dev/null || true
        # Refresh watchdog heartbeat before blocking read (generous timeout when seeding/idle, tight when in_flight>0)
        if (( in_flight > 0 )); then
            printf '%d %d\n' "$now" "$(( READ_TIMEOUT + 10 ))" > "$hb_file" 2>/dev/null || true
        else
            printf '%d %d\n' "$now" "$(( KEEPALIVE_INTERVAL + 35 ))" > "$hb_file" 2>/dev/null || true
        fi
        local mrc=0
        sock_read_msg_len || mrc=$?
        if (( mrc == 2 )); then
            # Read timed out (socket still open, peer idle)
            now=${EPOCHSECONDS:-$(date +%s)}
            if (( peer_bps > 0 || peer_ul_bps > 0 )); then
                peer_bps=0; peer_ul_bps=0; flush_peer_info
            fi
            if (( in_flight > 0 )); then
                # Peer stalled mid-block request -> disconnect so another peer takes the chunk
                break
            fi
            if (( _seed_on || peer_interested || metadata_only )); then
                if (( now - last_activity >= KEEPALIVE_INTERVAL )); then
                    sock_send_keepalive || break
                    last_activity=$now
                fi
                continue
            fi
            break
        elif (( mrc != 0 )); then
            break
        fi
        last_activity=${EPOCHSECONDS:-$(date +%s)}
        printf '%d %d\n' "$last_activity" "$(( KEEPALIVE_INTERVAL + 35 ))" > "$hb_file" 2>/dev/null || true

        local msg_len=$(( 16#$SOCK_HEX ))
        (( msg_len == 0 )) && continue
        (( msg_len > 262144 )) && break

        # Fast-path combined header read: for PIECE (len > 13), read id(1)+index(4)+begin(4) in ONE call!
        local msg_id payload_len pre_hdr=""
        if (( msg_len > 13 )); then
            sock_read_hex 9 || break
            msg_id=$(( 16#${SOCK_HEX:0:2} ))
            pre_hdr="${SOCK_HEX:2:16}"
            payload_len=$(( msg_len - 1 ))
        else
            sock_read_hex 1 || break
            msg_id=$(( 16#$SOCK_HEX ))
            payload_len=$(( msg_len - 1 ))
        fi

        case "$msg_id" in
            0) # CHOKE
                peer_choking=1
                if (( CLAIMED_PIECE >= 0 )); then
                    release_piece_lock "$CLAIMED_PIECE"
                    CLAIMED_PIECE=-1; in_flight=0; inflight_offs=(); inflight_lens=()
                fi
                flush_peer_info
                ;;
            1) # UNCHOKE
                peer_choking=0
                maybe_start_piece || break
                queue_requests || break
                flush_peer_info
                ;;
            2) # INTERESTED
                peer_interested=1
                local _mu="$MAX_UPLOADS"
                [[ -f "$WORKDIR/max_uploads" ]] && read -r _mu < "$WORKDIR/max_uploads" 2>/dev/null || true
                local _cur_u=0
                (( _mu > 0 )) && _cur_u=$(ls -1 "$WORKDIR/peers/unchoke" 2>/dev/null | wc -l)
                if (( am_choking )) && { (( _mu == 0 || _cur_u < _mu )) || [[ -f "$WORKDIR/peers/unchoke/$tag" ]]; }; then
                    : > "$WORKDIR/peers/unchoke/$tag" 2>/dev/null || true
                    sock_send_msg 1 "" || break
                    am_choking=0
                fi
                flush_peer_info
                ;;
            3) # NOT_INTERESTED
                peer_interested=0
                peer_ul_bps=0
                flush_peer_info
                ;;
            4) # HAVE
                (( payload_len != 4 )) && break
                sock_read_hex 4 || break
                local p_idx
                p_idx=$(hex_to_int "$SOCK_HEX")
                if (( p_idx < NUM_PIECES )); then
                    PEER_HAS["$p_idx"]=1
                    flush_avail
                    if (( ! metadata_only && ! am_interested )) && is_piece_wanted "$p_idx" && [[ ! -f "$WORKDIR/pieces/have/$p_idx" ]]; then
                        sock_send_msg 2 "" || break
                        am_interested=1
                    fi
                    maybe_start_piece || break
                fi
                ;;
            5) # BITFIELD
                local bf_hex="" rem_bf=$payload_len
                if [[ -n "$pre_hdr" ]]; then
                    bf_hex="$pre_hdr"; rem_bf=$(( payload_len - 8 ))
                fi
                if (( rem_bf > 0 )); then
                    sock_read_hex "$rem_bf" || break
                    bf_hex+="$SOCK_HEX"
                fi
                local b_i bit p_idx byte_val need_any=0
                for (( b_i = 0; b_i < payload_len; b_i++ )); do
                    byte_val=$(( 16#${bf_hex:b_i*2:2} ))
                    (( byte_val == 0 )) && continue
                    for (( bit = 0; bit < 8; bit++ )); do
                        if (( (byte_val >> (7 - bit)) & 1 )); then
                            p_idx=$(( b_i * 8 + bit ))
                            if (( p_idx < NUM_PIECES )); then
                                PEER_HAS["$p_idx"]=1
                                is_piece_wanted "$p_idx" && [[ ! -f "$WORKDIR/pieces/have/$p_idx" ]] && need_any=1
                            fi
                        fi
                    done
                done
                flush_avail
                if (( NUM_PIECES > 0 && ${#PEER_HAS[@]} >= NUM_PIECES )); then
                    peer_is_seeder=1
                    if (( we_are_seeder )); then break; fi
                fi
                if (( ! metadata_only && need_any && ! am_interested )); then
                    sock_send_msg 2 "" || break
                    am_interested=1
                fi
                maybe_start_piece || break
                ;;
            6) # REQUEST -> SEEDING
                (( payload_len != 12 )) && break
                sock_read_hex 12 || break
                local req_hex="$SOCK_HEX" r_idx r_begin r_len
                r_idx=$(hex_to_int "${req_hex:0:8}")
                r_begin=$(hex_to_int "${req_hex:8:8}")
                r_len=$(hex_to_int "${req_hex:16:8}")
                if (( ! am_choking && ! metadata_only && r_idx < NUM_PIECES && r_len > 0 && r_len <= 131072 )) \
                   && [[ -f "$WORKDIR/pieces/have/$r_idx" ]]; then
                    local p_sz p_off
                    p_sz=$(piece_size "$r_idx")
                    p_off=$(piece_global_offset "$r_idx")
                    if (( r_begin + r_len <= p_sz )); then
                        local hdr="$(int_to_hex $(( 9 + r_len )) 4)07${req_hex:0:16}"
                        if (( CRYPTO_MODE == 2 )); then
                            local blk_hex
                            blk_hex=$(storage_read_range "$(( p_off + r_begin ))" "$r_len" | bin_to_hex)
                            sock_write_hex "${hdr}${blk_hex}" || break
                        else
                            hex_to_bin "$hdr" >&4 2>/dev/null || break
                            storage_read_range "$(( p_off + r_begin ))" "$r_len" >&4 2>/dev/null || break
                        fi
                        ul_bytes=$(( ul_bytes + r_len ))
                        ul_win_bytes=$(( ul_win_bytes + r_len ))
                        printf '%d\n' "$ul_bytes" > "$ul_stat"
                        local _ums; _ums=$(now_ms)
                        local _udt=$(( _ums - ul_win_ms ))
                        if (( _udt >= 500 )); then
                            peer_ul_bps=$(( ul_win_bytes * 1000 / _udt ))
                            ul_win_bytes=0; ul_win_ms=$_ums
                            flush_peer_info
                        fi
                        local ul_lim="$MAX_UL_KBS"
                        [[ -f "$WORKDIR/max_ul" ]] && read -r ul_lim < "$WORKDIR/max_ul" 2>/dev/null || true
                        if (( ul_lim > 0 )); then
                            local acnt
                            acnt=$(ls -1 "$WORKDIR/peers/active" 2>/dev/null | wc -l)
                            throttle_bytes "$r_len" "$ul_lim" "$acnt"
                        fi
                        if (( SUPER_SEED && r_idx == super_seed_idx && r_begin + r_len >= p_sz )); then
                            super_seed_idx=$(( (super_seed_idx + 1) % NUM_PIECES ))
                            [[ -f "$WORKDIR/pieces/have/$super_seed_idx" ]] && sock_send_msg 4 "$(int_to_hex "$super_seed_idx" 4)" 2>/dev/null || true
                        fi
                    fi
                elif (( peer_fast )); then
                    sock_send_msg 16 "$req_hex" 2>/dev/null || true # BEP 6 REJECT_REQUEST
                fi
                ;;
            7) # PIECE (fast-path: id+index+begin already read in pre_hdr!)
                (( payload_len < 9 )) && break
                local ph_hex="$pre_hdr"
                if [[ -z "$ph_hex" ]]; then
                    sock_read_hex 8 || break
                    ph_hex="$SOCK_HEX"
                fi
                local p_idx=$(( 16#${ph_hex:0:8} ))
                local p_begin=$(( 16#${ph_hex:8:8} ))
                local blk_len=$(( payload_len - 8 ))

                if (( ! metadata_only && p_idx == CLAIMED_PIECE && p_begin >= CLAIMED_CHUNK_START && p_begin + blk_len <= CLAIMED_CHUNK_END )); then
                    local dst_piece_file="$piece_tmp"
                    [[ -n "$SHARED_PIECE_DIR" ]] && dst_piece_file="$SHARED_PIECE_DIR/data.bin"
                    # Read exact blk_len into RAM blk_tmp and VERIFY size == blk_len (dd exits 0 on EOF short-read!)
                    if (( CRYPTO_MODE == 2 )); then
                        sock_read_hex "$blk_len" || break
                        hex_to_bin "$SOCK_HEX" > "$blk_tmp"
                    else
                        dd bs="$blk_len" count=1 iflag=fullblock of="$blk_tmp" <&3 2>/dev/null || break
                    fi
                    local got_blk_sz
                    got_blk_sz=$(stat -c %s "$blk_tmp" 2>/dev/null || echo 0)
                    (( got_blk_sz != blk_len )) && break
                    dd if="$blk_tmp" of="$dst_piece_file" bs="$blk_len" count=1 \
                        oflag=seek_bytes seek="$p_begin" conv=notrunc 2>/dev/null || break

                    in_flight=$(( in_flight > 0 ? in_flight - 1 : 0 ))
                    if [[ -z "${GOT_BLKS[$p_begin]:-}" ]]; then
                        GOT_BLKS["$p_begin"]=1
                        received_bytes=$(( received_bytes + blk_len ))
                    fi
                    dl_bytes=$(( dl_bytes + blk_len ))
                    win_bytes=$(( win_bytes + blk_len ))

                    # Mark block done & record block sender IP for Smart Ban in shared piece mode!
                    if [[ -n "$SHARED_PIECE_DIR" ]]; then
                        local _blk_n=$(( p_begin / BLOCK_SIZE ))
                        : > "$SHARED_PIECE_DIR/bdone/$_blk_n" 2>/dev/null || true
                        printf '%s\n' "$ip" > "$SHARED_PIECE_DIR/bpeer/$_blk_n" 2>/dev/null || true
                    fi

                    # Adaptive PIPELINE_DEPTH + exact millisecond speed + stats/heartbeat every 64 KiB
                    if (( (received_bytes & 65535) == 0 || received_bytes >= chunk_target_bytes )); then
                        local now_s=${EPOCHSECONDS:-0} cur_ms
                        cur_ms=$(now_ms)
                        local wdt_ms=$(( cur_ms - win_ms ))
                        if (( wdt_ms >= 1000 )); then
                            peer_bps=$(( win_bytes * 1000 / wdt_ms ))
                            win_bytes=0; win_ms=$cur_ms
                            if (( peer_bps < 65536 )); then cur_pipeline=4
                            elif (( peer_bps < 262144 )); then cur_pipeline=16
                            elif (( peer_bps < 1048576 )); then cur_pipeline=32
                            elif (( peer_bps < 2097152 )); then cur_pipeline=64
                            else cur_pipeline=96; fi
                        fi
                        printf '%d\n' "$dl_bytes" > "$dl_stat"
                        printf '%d %d\n' "$now_s" "$(( READ_TIMEOUT + 10 ))" > "$hb_file"
                        if [[ -n "$SHARED_PIECE_DIR" && "$CLAIMED_CHUNK" -ge 0 ]]; then
                            printf '%s %s\n' "$my_pid" "$now_s" > "$SHARED_PIECE_DIR/clock/$CLAIMED_CHUNK/owner" 2>/dev/null || true
                        elif (( ! IN_ENDGAME )); then
                            printf '%s %s\n' "$my_pid" "$now_s" > "$WORKDIR/pieces/lock/$CLAIMED_PIECE/owner" 2>/dev/null || true
                        fi
                        flush_peer_info
                    fi

                    local eff_dl=$MAX_DL_KBS
                    [[ -f "$WORKDIR/max_dl" ]] && read -r eff_dl < "$WORKDIR/max_dl" 2>/dev/null || true
                    if (( eff_dl > 0 )); then
                        local acnt
                        acnt=$(ls -1 "$WORKDIR/peers/active" 2>/dev/null | wc -l)
                        throttle_bytes "$blk_len" "$eff_dl" "$acnt"
                    fi

                    if (( received_bytes >= chunk_target_bytes )); then
                        if [[ -n "$SHARED_PIECE_DIR" ]]; then
                            # Mark chunk done & check if ALL blocks of this shared piece are complete!
                            : > "$SHARED_PIECE_DIR/cdone/$CLAIMED_CHUNK" 2>/dev/null || true
                            rm -rf "$SHARED_PIECE_DIR/clock/$CLAIMED_CHUNK" 2>/dev/null || true
                            local tot_blks=$(( (cur_piece_len + BLOCK_SIZE - 1) / BLOCK_SIZE ))
                            local done_blks
                            done_blks=$(ls -1 "$SHARED_PIECE_DIR/bdone" 2>/dev/null | wc -l)
                            if (( done_blks >= tot_blks )) && mkdir "$SHARED_PIECE_DIR/commit" 2>/dev/null; then
                                if [[ ! -f "$WORKDIR/pieces/have/$CLAIMED_PIECE" ]] && verify_piece_file "$CLAIMED_PIECE" "$SHARED_PIECE_DIR/data.bin"; then
                                    if storage_write_piece "$CLAIMED_PIECE" "$SHARED_PIECE_DIR/data.bin"; then
                                        : > "$WORKDIR/pieces/have/$CLAIMED_PIECE"
                                        sock_send_msg 4 "$(int_to_hex "$CLAIMED_PIECE" 4)" 2>/dev/null || true
                                        log_dbg "Shared piece #$CLAIMED_PIECE verified (v$TORRENT_VERSION)!"
                                    fi
                                    rm -rf "$SHARED_PIECE_DIR" 2>/dev/null || true
                                else
                                    local act_sz
                                    act_sz=$(stat -c %s "$SHARED_PIECE_DIR/data.bin" 2>/dev/null || echo 0)
                                    log_warn "Shared piece #$CLAIMED_PIECE hash mismatch (got=${LAST_GOT_HASH:0:10} exp=${LAST_EXP_HASH:0:10} sz=$act_sz/$cur_piece_len) -> solo"
                                    # Smart Ban: attribute corrupt shared piece to contributing peer(s)!
                                    if [[ -d "$SHARED_PIECE_DIR/bpeer" ]]; then
                                        local -a _sips=()
                                        local _sip
                                        while IFS= read -r _sip; do
                                            [[ -n "$_sip" ]] && _sips+=("$_sip")
                                        done < <(cat "$SHARED_PIECE_DIR"/bpeer/* 2>/dev/null | sort -u)
                                        if (( ${#_sips[@]} == 1 )); then
                                            # Sole contributor to bad shared piece -> immediate strike!
                                            peer_record_strike "${_sips[0]}" >/dev/null 2>&1 || true
                                        elif (( ${#_sips[@]} > 1 )); then
                                            # Multiple contributors -> record soft suspect; 2+ corrupt shared pieces => strike!
                                            for _sip in "${_sips[@]}"; do
                                                local _sf="$WORKDIR/peers/suspects/${_sip//:/_}" _sc=0
                                                [[ -f "$_sf" ]] && read -r _sc < "$_sf" 2>/dev/null || _sc=0
                                                _sc=$(( _sc + 1 ))
                                                printf '%d\n' "$_sc" > "$_sf" 2>/dev/null || true
                                                if (( _sc >= 2 )); then
                                                    rm -f "$_sf" 2>/dev/null || true
                                                    peer_record_strike "$_sip" >/dev/null 2>&1 || true
                                                fi
                                            done
                                        fi
                                    fi
                                    : > "$WORKDIR/pieces/solo/$CLAIMED_PIECE" 2>/dev/null || true
                                    rm -rf "$SHARED_PIECE_DIR" 2>/dev/null || true
                                fi
                            fi
                            SHARED_PIECE_DIR=""; CLAIMED_CHUNK=-1; CLAIMED_PIECE=-1
                            maybe_start_piece || break
                        else
                            if [[ ! -f "$WORKDIR/pieces/have/$CLAIMED_PIECE" ]] && verify_piece_file "$CLAIMED_PIECE" "$piece_tmp"; then
                                if storage_write_piece "$CLAIMED_PIECE" "$piece_tmp"; then
                                    : > "$WORKDIR/pieces/have/$CLAIMED_PIECE"
                                    sock_send_msg 4 "$(int_to_hex "$CLAIMED_PIECE" 4)" 2>/dev/null || true
                                    log_dbg "Piece #$CLAIMED_PIECE verified (v$TORRENT_VERSION) from $peer"
                                fi
                            elif [[ ! -f "$WORKDIR/pieces/have/$CLAIMED_PIECE" ]]; then
                                log_warn "Piece #$CLAIMED_PIECE hash mismatch from $peer (got=${LAST_GOT_HASH:0:10} exp=${LAST_EXP_HASH:0:10})"
                                if peer_record_strike "$ip"; then
                                    release_piece_lock "$CLAIMED_PIECE"
                                    CLAIMED_PIECE=-1
                                    break
                                fi
                            fi
                            release_piece_lock "$CLAIMED_PIECE"
                            CLAIMED_PIECE=-1
                            maybe_start_piece || break
                        fi
                    else
                        # BEP 52 block-level on-the-fly verification if we have expected block hash!
                        if [[ "$TORRENT_VERSION" == "2" ]]; then
                            local b_idx=$(( p_begin / BLOCK_SIZE ))
                            local exp_bh="${V2_BLK_EXP[${CLAIMED_PIECE}_${b_idx}]:-}"
                            if [[ -n "$exp_bh" ]]; then
                                local got_bh
                                got_bh=$(dd if="$dst_piece_file" bs=16384 iflag=skip_bytes,count_bytes skip="$p_begin" count="$blk_len" 2>/dev/null | sha256sum | cut -d' ' -f1)
                                if [[ "$got_bh" != "$exp_bh" ]]; then
                                    log_warn "BEP 52 block hash mismatch on piece #$CLAIMED_PIECE block #$b_idx from $peer!"
                                    if peer_record_strike "$ip"; then
                                        release_piece_lock "$CLAIMED_PIECE"
                                        CLAIMED_PIECE=-1
                                        break
                                    fi
                                fi
                            fi
                        fi
                        queue_requests || break
                    fi
                else
                    if (( CRYPTO_MODE == 2 )); then sock_read_hex "$blk_len" || break
                    else timeout --foreground "$READ_TIMEOUT" dd bs="$blk_len" count=1 iflag=fullblock of=/dev/null <&3 2>/dev/null || break; fi
                fi
                ;;
            8) # CANCEL
                (( payload_len > 0 )) && { sock_read_hex "$payload_len" || break; }
                ;;
            13|17) # BEP 6 SUGGEST_PIECE / ALLOWED_FAST (4 bytes)
                (( payload_len > 0 )) && { sock_read_hex "$payload_len" || break; }
                ;;
            14) # BEP 6 HAVE_ALL
                if (( ! metadata_only )); then
                    local pi need_any=0
                    for (( pi = 0; pi < NUM_PIECES; pi++ )); do
                        PEER_HAS["$pi"]=1
                        is_piece_wanted "$pi" && [[ ! -f "$WORKDIR/pieces/have/$pi" ]] && need_any=1
                    done
                    flush_avail
                    peer_is_seeder=1
                    if (( we_are_seeder )); then break; fi
                    if (( need_any && ! am_interested )); then
                        sock_send_msg 2 "" || break
                        am_interested=1
                    fi
                    maybe_start_piece || break
                fi
                ;;
            15) # BEP 6 HAVE_NONE
                PEER_HAS=(); flush_avail
                ;;
            16) # BEP 6 REJECT_REQUEST (12 bytes)
                (( payload_len > 0 )) && { sock_read_hex "$payload_len" || break; }
                in_flight=$(( in_flight > 0 ? in_flight - 1 : 0 ))
                ;;
            20) # BEP 10 EXTENDED (ext_id + payload)
                (( payload_len < 1 )) && break
                local ext_id ep_hex=""
                if [[ -n "$pre_hdr" ]]; then
                    ext_id=$(( 16#${pre_hdr:0:2} ))
                    ep_hex="${pre_hdr:2:14}"
                    local rem_ep=$(( payload_len - 8 ))
                    if (( rem_ep > 0 )); then
                        sock_read_hex "$rem_ep" || break
                        ep_hex+="$SOCK_HEX"
                    fi
                else
                    sock_read_hex 1 || break
                    ext_id=$(( 16#$SOCK_HEX ))
                    local ep_len=$(( payload_len - 1 ))
                    sock_read_hex "$ep_len" || break
                    ep_hex="$SOCK_HEX"
                fi

                if (( ext_id == 0 )); then
                    # Extended handshake
                    benc_reset "$ep_hex"
                    if benc_parse_node "" 1; then
                        peer_ut_metadata="${BENC_VAL[.m.ut_metadata]:-0}"
                        peer_ut_pex="${BENC_VAL[.m.ut_pex]:-0}"
                        peer_meta_size="${BENC_VAL[.metadata_size]:-0}"
                        if [[ -n "${BENC_VAL[.v]:-}" ]]; then
                            local ext_v
                            ext_v=$(hex_to_str "${BENC_VAL[.v]}")
                            [[ -n "$ext_v" ]] && peer_client="${ext_v:0:22}"
                        fi
                        flush_peer_info
                        log_dbg "BEP 10 from $peer: ut_metadata=$peer_ut_metadata ut_pex=$peer_ut_pex meta_size=$peer_meta_size"
                        # If we are fetching magnet metadata and peer has it, request all 16KiB metadata pieces!
                        if (( metadata_only && peer_ut_metadata > 0 && peer_meta_size > 0 && peer_meta_size <= 4194304 )); then
                            local meta_pcs=$(( (peer_meta_size + 16383) / 16384 )) mp_i
                            mkdir -p "$WORKDIR/meta"
                            printf '%d\n' "$peer_meta_size" > "$WORKDIR/meta/size"
                            for (( mp_i = 0; mp_i < meta_pcs; mp_i++ )); do
                                [[ -f "$WORKDIR/meta/p_${mp_i}.bin" ]] && continue
                                local req_d="d8:msg_typei0e5:piecei${mp_i}ee"
                                sock_send_msg 20 "$(int_to_hex "$peer_ut_metadata" 1)$(str_to_hex "$req_d")" || break
                            done
                        fi
                    fi
                elif (( ext_id == OUR_EXT_METADATA )); then
                    # BEP 9 ut_metadata: bencoded dict followed immediately by raw metadata bytes (for msg_type=1)
                    benc_reset "$ep_hex"
                    if benc_parse_node "" 1; then
                        local mtype="${BENC_VAL[.msg_type]:-0}" mpiece="${BENC_VAL[.piece]:-0}"
                        if (( mtype == 0 && INFO_RAW_SIZE > 0 && peer_ut_metadata > 0 )); then
                            # Peer requests our metadata piece!
                            local off=$(( mpiece * 16384 ))
                            if (( off < INFO_RAW_SIZE )); then
                                local plen=$(( INFO_RAW_SIZE - off ))
                                (( plen > 16384 )) && plen=16384
                                local resp_d="d8:msg_typei1e5:piecei${mpiece}e10:total_sizei${INFO_RAW_SIZE}ee"
                                local piece_h
                                piece_h=$(dd if="$INFO_RAW_FILE" bs=16384 iflag=skip_bytes,count_bytes skip="$off" count="$plen" 2>/dev/null | bin_to_hex)
                                sock_send_msg 20 "$(int_to_hex "$peer_ut_metadata" 1)$(str_to_hex "$resp_d")${piece_h}" 2>/dev/null || true
                            fi
                        elif (( mtype == 1 && metadata_only )); then
                            # Received metadata piece! Raw bytes start at BENC_POS
                            local total_sz="${BENC_VAL[.total_size]:-$peer_meta_size}"
                            local raw_piece_hex="${ep_hex:BENC_POS}"
                            mkdir -p "$WORKDIR/meta"
                            hex_to_bin "$raw_piece_hex" > "$WORKDIR/meta/p_${mpiece}.bin"
                            local meta_pcs=$(( (total_sz + 16383) / 16384 ))
                            local got_pcs
                            got_pcs=$(ls -1 "$WORKDIR"/meta/p_*.bin 2>/dev/null | wc -l)
                            if (( got_pcs >= meta_pcs )) && [[ ! -f "$WORKDIR/magnet_ready" ]]; then
                                local assembled="$WORKDIR/meta/info.bin" pi
                                : > "$assembled"
                                for (( pi = 0; pi < meta_pcs; pi++ )); do
                                    cat "$WORKDIR/meta/p_${pi}.bin" >> "$assembled"
                                done
                                local ok_hash=0
                                if [[ -n "$INFO_HASH_V1" ]] && [[ "$(sha1sum "$assembled" | cut -d' ' -f1)" == "$INFO_HASH_V1" ]]; then
                                    ok_hash=1
                                elif [[ -n "$INFO_HASH_V2" ]] && [[ "$(sha256sum "$assembled" | cut -d' ' -f1)" == "$INFO_HASH_V2" ]]; then
                                    ok_hash=1
                                fi
                                if (( ok_hash )); then
                                    # Wrap verified raw info dict into a valid .torrent file!
                                    {
                                        printf 'd4:info'
                                        cat "$assembled"
                                        printf 'e'
                                    } > "$WORKDIR/magnet.torrent"
                                    : > "$WORKDIR/magnet_ready"
                                    log_ok "Magnet metadata (BEP 9) verified & assembled ($total_sz bytes) from $peer!"
                                    break
                                else
                                    rm -f "$WORKDIR"/meta/p_*.bin "$assembled"
                                fi
                            fi
                        fi
                    fi
                elif (( ext_id == OUR_EXT_PEX && ENABLE_PEX && ! TORRENT_PRIVATE )); then
                    # BEP 11 ut_pex: extract compact IPv4 (.added) and IPv6 (.added6) peers
                    benc_reset "$ep_hex"
                    if benc_parse_node "" 1; then
                        local pex_added=0 pex_added6=0
                        [[ "${BENC_TYPE[.added]:-}" == "s" ]] && pex_added=$(parse_compact_peers "${BENC_VAL[.added]}" "$WORKDIR/peers/known")
                        [[ "${BENC_TYPE[.added6]:-}" == "s" ]] && pex_added6=$(parse_compact_peers6 "${BENC_VAL[.added6]}" "$WORKDIR/peers/known")
                        (( pex_added + pex_added6 > 0 )) && log_dbg "PEX (BEP 11) from $peer: +$(( pex_added + pex_added6 )) peer(s)"
                    fi
                fi
                ;;
            21) # BEP 52 HASH_REQUEST (48 bytes: pieces_root(32) + base_layer(4) + index(4) + length(4) + proof_layers(4))
                local hreq="$pre_hdr" rem_hr=$(( ${#pre_hdr} > 0 ? payload_len - 8 : payload_len ))
                (( rem_hr > 0 )) && { sock_read_hex "$rem_hr" || break; hreq+="$SOCK_HEX"; }
                (( payload_len != 48 )) && continue
                local hr_root="${hreq:0:64}"
                local hr_layer=$(( 16#${hreq:64:8} ))
                local hr_idx=$(( 16#${hreq:72:8} ))
                local hr_len=$(( 16#${hreq:80:8} ))
                # Serve layer-0 (16 KiB block) SHA-256 hashes if we have the matching v2 file!
                local fi_match=-1 fi_i
                for (( fi_i = 0; fi_i < NUM_FILES; fi_i++ )); do
                    if [[ "${FILE_V2_ROOTS[fi_i]:-}" == "$hr_root" ]]; then fi_match=$fi_i; break; fi
                done
                if (( fi_match >= 0 && hr_layer == 0 && hr_len > 0 && hr_len <= 512 )); then
                    local hashes_hex="" bi off blen bh fsz="${FILE_LENGTHS[fi_match]}" foff="${FILE_OFFSETS[fi_match]}"
                    for (( bi = 0; bi < hr_len; bi++ )); do
                        off=$(( (hr_idx + bi) * BLOCK_SIZE ))
                        if (( off >= fsz )); then
                            hashes_hex+="${MERKLE_ZERO[0]}"
                        else
                            blen=$(( fsz - off )); (( blen > BLOCK_SIZE )) && blen=$BLOCK_SIZE
                            bh=$(storage_read_range "$(( foff + off ))" "$blen" | sha256sum | cut -d' ' -f1)
                            hashes_hex+="$bh"
                        fi
                    done
                    sock_send_msg 22 "${hreq}${hashes_hex}" 2>/dev/null || true
                    log_dbg "BEP 52: served $hr_len block hashes to $peer"
                else
                    sock_send_msg 23 "$hreq" 2>/dev/null || true
                fi
                ;;
            22) # BEP 52 HASHES (48-byte header + N * 32-byte SHA-256 hashes)
                local h_resp="$pre_hdr" rem_hs=$(( ${#pre_hdr} > 0 ? payload_len - 8 : payload_len ))
                (( rem_hs > 0 )) && { sock_read_hex "$rem_hs" || break; h_resp+="$SOCK_HEX"; }
                (( payload_len < 48 )) && continue
                local hs_root="${h_resp:0:64}" hs_layer=$(( 16#${h_resp:64:8} )) hs_idx=$(( 16#${h_resp:72:8} )) hs_len=$(( 16#${h_resp:80:8} ))
                local hs_body="${h_resp:96}"
                if (( hs_layer == 0 && ${#hs_body} >= hs_len * 64 )); then
                    # Map received 16KiB block hashes into V2_BLK_EXP[<piece>_<blk>] for instant verification!
                    local bpp=$(( PIECE_LENGTH / BLOCK_SIZE )) bi p_i b_i
                    for (( bi = 0; bi < hs_len; bi++ )); do
                        p_i=$(( (hs_idx + bi) / bpp ))
                        b_i=$(( (hs_idx + bi) % bpp ))
                        V2_BLK_EXP["${p_i}_${b_i}"]="${hs_body:bi*64:64}"
                    done
                    log_dbg "BEP 52: cached $hs_len block hashes from $peer"
                elif (( hs_layer > 0 && hs_idx == 0 && ${#hs_body} >= hs_len * 64 )); then
                    # Piece-layer hashes for v2 magnet: save to $WORKDIR/v2_layers/<root>
                    mkdir -p "$WORKDIR/v2_layers" 2>/dev/null || true
                    printf '%s\n' "${hs_body:0:hs_len*64}" > "$WORKDIR/v2_layers/${hs_root}" 2>/dev/null || true
                    log_ok "BEP 52: fetched piece layer ($hs_len hashes) for ${hs_root:0:12} from $peer"
                fi
                ;;
            23) # BEP 52 HASH_REJECT
                local rem_rej=$(( ${#pre_hdr} > 0 ? payload_len - 8 : payload_len ))
                (( rem_rej > 0 )) && { sock_read_hex "$rem_rej" || break; }
                ;;
            *)
                local rem_unk=$(( ${#pre_hdr} > 0 ? payload_len - 8 : payload_len ))
                if (( rem_unk > 0 )); then
                    if (( CRYPTO_MODE == 2 )); then sock_read_hex "$rem_unk" || break
                    else timeout --foreground "$READ_TIMEOUT" dd bs="$rem_unk" count=1 iflag=fullblock of=/dev/null <&3 2>/dev/null || break; fi
                fi
                ;;
        esac
    done
    exit 0
}

# ==============================================================================
# Magnet Metadata Fetch Phase (BEP 9 + BEP 10 + Trackers + DHT + PEX)
# ==============================================================================

resolve_magnet_metadata() {
    log_info "Resolving magnet metadata (BEP 9/10) for $TORRENT_NAME..."
    log_info "InfoHash: $INFO_HASH_HEX (v$TORRENT_VERSION)"

    # Precompute session DH keypair once if MSE/PE is actively preferred/required
    if [[ "$ENCRYPT_MODE" == "prefer" || "$ENCRYPT_MODE" == "require" || "$ENCRYPT_MODE" == "rc4" ]]; then
        dh_ensure_session_keypair
    fi

    local mp
    for mp in "${MANUAL_PEERS[@]}"; do printf '%s\n' "$mp" >> "$WORKDIR/peers/known"; done
    announce_all_trackers "started" 0 0 0

    local elapsed=0
    while [[ ! -f "$WORKDIR/magnet_ready" && ! -f "$WORKDIR/stop" ]]; do
        if [[ -s "$WORKDIR/peers/known" ]]; then
            local active_cnt peer tag
            active_cnt=$(ls -1 "$WORKDIR/peers/active" 2>/dev/null | wc -l)
            while IFS= read -r peer; do
                [[ -z "$peer" ]] && continue
                (( active_cnt >= MAX_PEERS )) && break
                tag="${peer%:*}_${peer##*:}"
                [[ -f "$WORKDIR/peers/active/$tag" ]] && continue
                peer_worker "$peer" 1 &
                active_cnt=$(( active_cnt + 1 ))
            done < "$WORKDIR/peers/known"
        fi
        sleep 1
        elapsed=$(( elapsed + 1 ))
        if (( elapsed % 20 == 0 )); then
            announce_all_trackers "" 0 0 0
        fi
    done

    # Stop metadata-only workers cleanly
    local p
    for p in $(jobs -p 2>/dev/null); do kill "$p" 2>/dev/null || true; done
    wait 2>/dev/null || true
    # Metadata-only sessions must not leave their peers in reconnect cooldown
    rm -f "$WORKDIR"/peers/active/* "$WORKDIR"/peers/cooldown/* 2>/dev/null || true

    [[ -f "$WORKDIR/magnet.torrent" ]]
}

# ==============================================================================
# Coordinator & Live Progress Bar UI
# ==============================================================================

sum_stat_files() {
    local pattern="$1" total=0 v f
    for f in $pattern; do
        [[ -f "$f" ]] || continue
        read -r v < "$f" 2>/dev/null || v=0
        total=$(( total + v ))
    done
    printf '%d' "$total"
}

reclaim_stale_locks() {
    local now=${EPOCHSECONDS:-$(date +%s)} ldir owner_pid ts
    for ldir in "$WORKDIR"/pieces/lock/*; do
        [[ -d "$ldir" ]] || continue
        if [[ -f "$ldir/owner" ]]; then
            read -r owner_pid ts < "$ldir/owner" 2>/dev/null || { owner_pid=0; ts=0; }
            if ! kill -0 "$owner_pid" 2>/dev/null || (( now - ts > STALE_LOCK_SEC )); then
                rm -rf "$ldir" 2>/dev/null || true
            fi
        else
            rm -rf "$ldir" 2>/dev/null || true
        fi
    done
    # Also reclaim stale chunk locks inside shared wip pieces!
    local cdir
    for cdir in "$WORKDIR"/pieces/wip/*/clock/*; do
        [[ -d "$cdir" ]] || continue
        if [[ -f "$cdir/owner" ]]; then
            read -r owner_pid ts < "$cdir/owner" 2>/dev/null || { owner_pid=0; ts=0; }
            if ! kill -0 "$owner_pid" 2>/dev/null || (( now - ts > 60 )); then
                rm -rf "$cdir" 2>/dev/null || true
            fi
        else
            rm -rf "$cdir" 2>/dev/null || true
        fi
    done

    # Prune ghost active/* files (from SIGKILLed workers) and kill peers stuck in Connecting... > 7s!
    local af ptag wpid sts
    for af in "$WORKDIR"/peers/active/*; do
        [[ -f "$af" ]] || continue
        ptag="${af##*/}"
        [[ "$ptag" == webseed_* ]] && continue
        wpid=0; sts=0
        read -r wpid sts < "$af" 2>/dev/null || true
        if (( wpid <= 0 )) || ! kill -0 "$wpid" 2>/dev/null; then
            rm -f "$af" "$WORKDIR/peers/info/$ptag" "$WORKDIR/peers/avail/$ptag" 2>/dev/null || true
            printf '%d\n' "$now" > "$WORKDIR/peers/cooldown/$ptag" 2>/dev/null || true
        elif [[ ! -f "$WORKDIR/peers/info/$ptag" ]] && (( sts > 0 && now - sts >= CONNECT_TIMEOUT + 1 )); then
            kill_tree "$wpid" KILL
            rm -f "$af" "$WORKDIR/peers/avail/$ptag" 2>/dev/null || true
            printf '%d\n' "$now" > "$WORKDIR/peers/cooldown/$ptag" 2>/dev/null || true
        fi
    done
}

# Tit-for-Tat + Optimistic Unchoke (every 30s) upload slot scheduler
OPT_UNCHOKE_TAG=""
LAST_OPT_UNCHOKE=0
manage_upload_slots() {
    local is_seeding="${1:-0}"
    local eff_mu="$MAX_UPLOADS"
    [[ -f "$WORKDIR/max_uploads" ]] && read -r eff_mu < "$WORKDIR/max_uploads" 2>/dev/null || true
    (( eff_mu <= 0 )) && return 0

    local now=${EPOCHSECONDS:-0}
    local -a interested_lines=()
    local f p_addr p_cli p_fl p_dl p_ul p_pc p_bps p_cts p_pid p_ubps ptag score
    for f in "$WORKDIR"/peers/info/*; do
        [[ -f "$f" ]] || continue
        ptag="${f##*/}"
        p_bps=0; p_ubps=0
        IFS='|' read -r p_addr p_cli p_fl p_dl p_ul p_pc p_bps p_cts p_pid p_ubps < "$f" 2>/dev/null || continue
        [[ "$p_fl" == *U* || "$p_fl" == *u* ]] || continue
        # When downloading: rank by peer's DL speed to us (Tit-for-Tat); when seeding: rank by UL speed
        if (( is_seeding )); then score="${p_ubps:-0}"; else score="${p_bps:-0}"; fi
        interested_lines+=("${score} ${ptag}")
    done

    rm -f "$WORKDIR"/peers/unchoke/* 2>/dev/null || true
    (( ${#interested_lines[@]} == 0 )) && return 0

    # Sort descending by score
    local -a sorted_tags=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && sorted_tags+=("${line#* }")
    done < <(printf '%s\n' "${interested_lines[@]}" | sort -rn)

    local regular=$(( eff_mu > 1 ? eff_mu - 1 : eff_mu ))
    local i
    for (( i = 0; i < regular && i < ${#sorted_tags[@]}; i++ )); do
        : > "$WORKDIR/peers/unchoke/${sorted_tags[i]}" 2>/dev/null || true
    done

    # Optimistic unchoke slot: pick 1 random peer from the remaining interested pool every 30s
    if (( eff_mu > 1 && ${#sorted_tags[@]} > regular )); then
        local -a pool=("${sorted_tags[@]:$regular}")
        local keep_opt=0 pt
        if [[ -n "$OPT_UNCHOKE_TAG" ]] && (( now - LAST_OPT_UNCHOKE < 30 )); then
            for pt in "${pool[@]}"; do [[ "$pt" == "$OPT_UNCHOKE_TAG" ]] && { keep_opt=1; break; }; done
        fi
        if (( ! keep_opt )); then
            OPT_UNCHOKE_TAG="${pool[$(( RANDOM % ${#pool[@]} ))]}"
            LAST_OPT_UNCHOKE=$now
            log_dbg "Tit-for-Tat: optimistic unchoke -> $OPT_UNCHOKE_TAG"
        fi
        : > "$WORKDIR/peers/unchoke/$OPT_UNCHOKE_TAG" 2>/dev/null || true
    fi
}

# Anti-snubbing: rotate out slowest/choked peers when slots are full and fresh peers exist!
rotate_slow_peers() {
    local active_cnt="${1:-$MAX_PEERS}" force="${2:-0}"
    (( ! force && active_cnt < MAX_PEERS )) && return 0
    local now=${EPOCHSECONDS:-0}
    local f p_addr p_cli p_fl p_dl p_ul p_pc p_bps p_cts p_pid
    local killed=0
    for f in "$WORKDIR"/peers/info/*; do
        [[ -f "$f" ]] || continue
        (( killed >= 3 )) && break
        IFS='|' read -r p_addr p_cli p_fl p_dl p_ul p_pc p_bps p_cts p_pid < "$f" 2>/dev/null || continue
        [[ -z "$p_pid" || -z "$p_cts" ]] && continue
        # Never kill a peer we are actively uploading to!
        [[ "$p_fl" == *U* ]] && continue
        # Connected >= 20s and giving < 8 KiB/s (or choked)
        if (( now - p_cts >= 20 && ${p_bps:-0} < 8192 )); then
            local ptag="${f##*/}"
            printf '%d\n' "$now" > "$WORKDIR/peers/cooldown/$ptag" 2>/dev/null || true
            kill_tree "$p_pid" KILL
            rm -f "$f" "$WORKDIR/peers/active/$ptag" "$WORKDIR/peers/avail/$ptag" 2>/dev/null || true
            log_dbg "Anti-snubbing: rotated slow peer $p_addr (${p_bps:-0} B/s)"
            killed=$(( killed + 1 ))
        fi
    done
}

draw_progress() {
    (( QUIET )) && return 0
    local have="$1" total="$2" dl_spd="$3" ul_spd="$4" active_p="$5"
    local pct10=$(( total > 0 ? have * 1000 / total : 1000 ))
    local pct_whole=$(( pct10 / 10 )) pct_frac=$(( pct10 % 10 ))
    local bar_w=20
    local filled=$(( pct_whole * 20 / 100 ))
    local empty=$(( 20 - filled ))
    local bar="" i
    for (( i = 0; i < filled; i++ )); do bar+="#"; done
    for (( i = 0; i < empty; i++ )); do bar+="-"; done

    local have_bytes=$(( have * PIECE_LENGTH ))
    (( have_bytes > TOTAL_LENGTH )) && have_bytes=$TOTAL_LENGTH
    local rem_bytes=$(( TOTAL_LENGTH - have_bytes ))
    local eta_s=-1
    (( dl_spd > 0 )) && eta_s=$(( rem_bytes / dl_spd ))

    local state="DL"
    (( have >= total )) && state="SEED"
    local enc_tag=""
    [[ "$ENCRYPT_MODE" != "off" ]] && enc_tag=" ENC:$ENCRYPT_MODE"

    printf '\r\033[K[%s v%s%s] [%s] %3d.%d%% | %d/%d pcs | D:%s/s U:%s/s | P:%d | ETA:%s' \
        "$state" "$TORRENT_VERSION" "$enc_tag" "$bar" "$pct_whole" "$pct_frac" "$have" "$total" \
        "$(format_bytes "$dl_spd")" "$(format_bytes "$ul_spd")" \
        "$active_p" "$(format_eta "$eta_s")" >&2
}

# ==============================================================================
# Optional socat + openssl Services: Incoming Listener, LSD (BEP 14), UPnP, NAT-PMP
# ==============================================================================

# Self-invoked handler for incoming TCP peers accepted by socat TCP-LISTEN
# socat EXEC cannot carry paths with spaces, so settings travel through a file
save_incoming_opts() {
    local f="$IPFILTER_FILE"
    [[ -n "$f" ]] && f=$(readlink -f "$f")
    printf '%s\n' "$ENCRYPT_MODE" "$f" "$BAN_THRESHOLD" "$ENABLE_PEX" "$ENABLE_DHT" \
        "$MAX_DL_KBS" "$MAX_UL_KBS" > "$1/incoming_opts"
}

load_incoming_opts() {
    [[ -f "$1/incoming_opts" ]] || return 1
    { IFS= read -r ENCRYPT_MODE; IFS= read -r IPFILTER_FILE; IFS= read -r BAN_THRESHOLD
      IFS= read -r ENABLE_PEX; IFS= read -r ENABLE_DHT; IFS= read -r MAX_DL_KBS
      IFS= read -r MAX_UL_KBS; } < "$1/incoming_opts"
    load_ipfilter >/dev/null 2>&1
}

run_incoming_peer() {
    WORKDIR="$INCOMING_WORKDIR"
    load_incoming_opts "$WORKDIR" || exit 1
    [[ -f "$WORKDIR/incoming_torrent" ]] && IFS= read -r TORRENT_FILE < "$WORKDIR/incoming_torrent" || TORRENT_FILE="$INCOMING_TORRENT"
    [[ -f "$WORKDIR/incoming_peer_id" ]] && IFS= read -r PEER_ID < "$WORKDIR/incoming_peer_id" || PEER_ID="$INCOMING_PEER_ID"
    [[ -f "$WORKDIR/incoming_outdir" ]]  && IFS= read -r OUT_DIR < "$WORKDIR/incoming_outdir" || true
    [[ -f "$WORKDIR/incoming_select" ]]  && IFS= read -r SELECT_FILTER < "$WORKDIR/incoming_select" || true
    [[ -f "$WORKDIR/seed_mode" ]]        && read -r SEED_AFTER < "$WORKDIR/seed_mode" || true
    PEER_ID_HEX=$(str_to_hex "$PEER_ID")
    load_torrent "$TORRENT_FILE" >/dev/null 2>&1 || exit 1
    local remote_ip="${SOCAT_PEERADDR:-127.0.0.1}"
    local remote_port="${SOCAT_PEERPORT:-0}"
    [[ "$remote_ip" == *:* ]] && remote_ip="[$remote_ip]"
    peer_worker "${remote_ip}:${remote_port}" 0 1
}

# Multi-torrent incoming multiplexer: reads 68B handshake, routes by info_hash to matching job!
run_incoming_mux() {
    local hs_hex
    hs_hex=$(timeout 10 dd bs=68 count=1 iflag=fullblock 2>/dev/null | bin_to_hex)
    (( ${#hs_hex} != 136 )) && exit 1
    [[ "${hs_hex:0:40}" != "13426974546f7272656e742070726f746f636f6c" ]] && exit 1
    local want_ih="${hs_hex:56:40}"

    local jdir j_ih matched=""
    for jdir in "$MUX_SESSION_DIR"/jobs/*; do
        [[ -f "$jdir/info_hash" && -f "$jdir/torrent_file" ]] || continue
        read -r j_ih < "$jdir/info_hash" 2>/dev/null || continue
        if [[ "$j_ih" == "$want_ih" ]]; then
            matched="$jdir"; break
        fi
    done
    [[ -z "$matched" ]] && exit 1

    WORKDIR="$matched"
    load_incoming_opts "$MUX_SESSION_DIR" || exit 1
    IFS= read -r TORRENT_FILE < "$matched/torrent_file"
    [[ -f "$MUX_SESSION_DIR/incoming_outdir" ]] && IFS= read -r OUT_DIR < "$MUX_SESSION_DIR/incoming_outdir" || true
    generate_peer_id
    load_torrent "$TORRENT_FILE" >/dev/null 2>&1 || exit 1
    PRE_READ_PEER_HS="$hs_hex"
    local remote_ip="${SOCAT_PEERADDR:-127.0.0.1}"
    local remote_port="${SOCAT_PEERPORT:-0}"
    [[ "$remote_ip" == *:* ]] && remote_ip="[$remote_ip]"
    peer_worker "${remote_ip}:${remote_port}" 0 1
}

start_incoming_listener() {
    (( ! LISTEN_ENABLED )) && return 0
    if (( ! HAS_SOCAT )); then
        log_warn "--listen requested, but 'socat' not found (running outbound-only)"
        return 0
    fi
    local self_path
    self_path=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
    # Pass paths via WORKDIR files + symlink so spaces/special chars in torrent paths NEVER break socat EXEC!
    ln -sf "$self_path" "$WORKDIR/self.sh"
    printf '%s\n' "$TORRENT_FILE" > "$WORKDIR/incoming_torrent"
    printf '%s\n' "$PEER_ID" > "$WORKDIR/incoming_peer_id"
    printf '%s\n' "$OUT_DIR" > "$WORKDIR/incoming_outdir"
    [[ -n "$SELECT_FILTER" ]] && printf '%s\n' "$SELECT_FILTER" > "$WORKDIR/incoming_select"
    printf '%d\n' "$SEED_AFTER" > "$WORKDIR/seed_mode"
    save_incoming_opts "$WORKDIR"
    local cmd="bash ${WORKDIR}/self.sh --_incoming ${WORKDIR}"
    (( ! SEED_AFTER )) && cmd+=" --no-seed"
    (( SUPER_SEED )) && cmd+=" --super-seed"
    (( MAX_UL_KBS > 0 )) && cmd+=" --max-ul ${MAX_UL_KBS}"
    (( MAX_DL_KBS > 0 )) && cmd+=" --max-dl ${MAX_DL_KBS}"

    log_info "Listening for incoming peers on TCP port $LISTEN_PORT (socat)..."
    socat "TCP-LISTEN:${LISTEN_PORT},reuseaddr,fork" "EXEC:${cmd}" 2>/dev/null &
}

# BEP 14: Local Service Discovery (UDP multicast 239.192.152.143:6771 via socat)
lsd_start() {
    (( ! ENABLE_LSD || TORRENT_PRIVATE )) && return 0
    if (( ! HAS_SOCAT )); then
        log_dbg "LSD skipped: 'socat' not found"
        return 0
    fi
    log_info "LSD (BEP 14): starting LAN peer discovery on 239.192.152.143:6771..."
    local lsd_cookie
    lsd_cookie=$(dd if=/dev/urandom bs=4 count=1 2>/dev/null | bin_to_hex)

    # Receiver loop
    (
        socat -u "UDP4-RECVFROM:6771,ip-add-membership=239.192.152.143:0.0.0.0,reuseaddr,fork" \
            EXEC:"bash -c 'msg=\$(cat); printf \"%s\n%s\n\" \"\$SOCAT_PEERADDR\" \"\$msg\"'" 2>/dev/null | \
        while IFS= read -r sender_ip; do
            local p_port="" p_ih="" p_ck="" line
            while IFS= read -r line; do
                line="${line%$'\r'}"
                [[ -z "$line" ]] && break
                case "${line,,}" in
                    port:*)     p_port="${line#*:}"; p_port="${p_port// /}" ;;
                    infohash:*) p_ih="${line#*:}"; p_ih="${p_ih// /}"; p_ih="${p_ih,,}" ;;
                    cookie:*)   p_ck="${line#*:}"; p_ck="${p_ck// /}" ;;
                esac
            done
            if [[ "$p_ih" == "$INFO_HASH_HEX" && "$p_ck" != "$lsd_cookie" && -n "$p_port" && -n "$sender_ip" ]]; then
                printf '%s:%s\n' "$sender_ip" "$p_port" >> "$WORKDIR/peers/known"
                log_ok "LSD (BEP 14): found LAN peer ${sender_ip}:${p_port}"
            fi
        done
    ) &

    # Periodic broadcaster
    (
        while [[ ! -f "$WORKDIR/stop" ]]; do
            printf 'BT-SEARCH * HTTP/1.1\r\nHost: 239.192.152.143:6771\r\nPort: %d\r\nInfohash: %s\r\ncookie: %s\r\n\r\n' \
                "$LISTEN_PORT" "$INFO_HASH_HEX" "$lsd_cookie" \
                | socat - "UDP4-DATAGRAM:239.192.152.143:6771" 2>/dev/null || true
            sleep 60
        done
    ) &
}

# RFC 6886 NAT-PMP Port Mapping (pure /proc/net/route + /dev/udp!)
natpmp_map_port() {
    (( ! ENABLE_NATPMP )) && return 0
    local gw_hex="" iface dest gw _rest
    while read -r iface dest gw _rest; do
        if [[ "$dest" == "00000000" && -n "$gw" ]]; then
            gw_hex="$gw"; break
        fi
    done < /proc/net/route 2>/dev/null
    [[ ${#gw_hex} -ne 8 ]] && { log_warn "NAT-PMP: could not determine default gateway"; return 1; }

    local gw_ip="$(( 16#${gw_hex:6:2} )).$(( 16#${gw_hex:4:2} )).$(( 16#${gw_hex:2:2} )).$(( 16#${gw_hex:0:2} ))"
    local req_hex="00020000$(int_to_hex "$LISTEN_PORT" 2)$(int_to_hex "$LISTEN_PORT" 2)00000e10"
    local resp_file="$WORKDIR/natpmp.bin"
    if timeout 3 bash -c '
        hex2bin() { local h="$1" i l=${#1} o=""; for (( i=0; i<l; i+=2 )); do o+="\\x${h:i:2}"; done; printf "%b" "$o"; }
        exec 3<>"/dev/udp/$1/5351" 2>/dev/null || exit 1
        hex2bin "$2" >&3 || exit 1
        dd bs=64 count=1 <&3 > "$3" 2>/dev/null || exit 1
        exec 3<&- 3>&-
    ' _ "$gw_ip" "$req_hex" "$resp_file" 2>/dev/null; then
        local rhex
        rhex=$(bin_to_hex < "$resp_file"); rm -f "$resp_file"
        if (( ${#rhex} >= 32 )) && [[ "${rhex:4:4}" == "0000" ]]; then
            local ext_port=$(( 16#${rhex:20:4} ))
            log_ok "NAT-PMP: mapped TCP port $LISTEN_PORT -> external $ext_port via $gw_ip"
            return 0
        fi
    fi
    rm -f "$resp_file"
    log_dbg "NAT-PMP: gateway $gw_ip did not respond"
    return 1
}

# UPnP IGD Port Mapping (SSDP multicast via socat + SOAP AddPortMapping via /dev/tcp)
upnp_map_port() {
    (( ! ENABLE_UPNP )) && return 0
    if (( ! HAS_SOCAT )); then
        log_warn "UPnP requires 'socat' for SSDP multicast"
        return 1
    fi
    local ssdp_req=$'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n'
    local ssdp_resp
    ssdp_resp=$(printf '%s' "$ssdp_req" | timeout 3 socat - "UDP4-DATAGRAM:239.255.255.250:1900" 2>/dev/null || true)
    local loc="" line
    while IFS= read -r line; do
        line="${line%$'\r'}"
        if [[ "${line,,}" == location:* ]]; then
            loc="${line#*:}"; loc="${loc# }"; break
        fi
    done <<< "$ssdp_resp"
    [[ "$loc" != http://* ]] && { log_dbg "UPnP: no IGD router discovered"; return 1; }

    local rest="${loc#http://}"
    local hostport="${rest%%/*}"
    local path="/${rest#*/}"
    local host="${hostport%:*}" port="${hostport##*:}"
    [[ "$host" == "$port" ]] && port=80

    # Fetch device XML to locate WANIPConnection controlURL
    local xml
    xml=$(timeout 4 bash -c '
        exec 3<>"/dev/tcp/$1/$2" 2>/dev/null || exit 1
        printf "GET %s HTTP/1.1\r\nHost: %s:%s\r\nConnection: close\r\n\r\n" "$3" "$1" "$2" >&3
        cat <&3
    ' _ "$host" "$port" "$path" 2>/dev/null || true)
    [[ "$xml" != *"WANIPConnection"* ]] && { log_dbg "UPnP: WANIPConnection service not found"; return 1; }

    local after_svc="${xml#*WANIPConnection}"
    local ctrl="${after_svc#*<controlURL>}"
    ctrl="${ctrl%%</controlURL>*}"
    [[ -z "$ctrl" || "$ctrl" == "$after_svc" ]] && return 1
    [[ "$ctrl" != /* ]] && ctrl="/$ctrl"

    # Determine our LAN IP toward router from /proc/net/fib_trie (pure bash, 0 external tools!)
    local local_ip="0.0.0.0" prev_l="" l
    while IFS= read -r l; do
        if [[ "$l" == *"/32 host LOCAL"* && "$prev_l" =~ ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]]; then
            local cand="${BASH_REMATCH[1]}"
            if [[ "$cand" != 127.* && "$cand" != 0.* ]]; then
                local_ip="$cand"; break
            fi
        fi
        prev_l="$l"
    done < /proc/net/fib_trie 2>/dev/null || true
    local soap="<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:AddPortMapping xmlns:u=\"urn:schemas-upnp-org:service:WANIPConnection:1\"><NewRemoteHost></NewRemoteHost><NewExternalPort>${LISTEN_PORT}</NewExternalPort><NewProtocol>TCP</NewProtocol><NewInternalPort>${LISTEN_PORT}</NewInternalPort><NewInternalClient>${local_ip}</NewInternalClient><NewEnabled>1</NewEnabled><NewPortMappingDescription>SHaring</NewPortMappingDescription><NewLeaseDuration>3600</NewLeaseDuration></u:AddPortMapping></s:Body></s:Envelope>"

    local upnp_resp
    upnp_resp=$(timeout 4 bash -c '
        exec 3<>"/dev/tcp/$1/$2" 2>/dev/null || exit 1
        printf "POST %s HTTP/1.1\r\nHost: %s:%s\r\nContent-Type: text/xml; charset=\"utf-8\"\r\nSOAPAction: \"urn:schemas-upnp-org:service:WANIPConnection:1#AddPortMapping\"\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" \
            "$3" "$1" "$2" "${#4}" "$4" >&3
        cat <&3 | head -n 1
    ' _ "$host" "$port" "$ctrl" "$soap" 2>/dev/null || true)
    if [[ "$upnp_resp" == *"200 OK"* ]]; then
        log_ok "UPnP: mapped TCP port $LISTEN_PORT on $host:$port"
        return 0
    fi
    log_dbg "UPnP: AddPortMapping failed on $host:$port"
    return 1
}

# BEP 5 DHT UDP Responder (via socat UDP4-RECVFROM, handles ping/find_node/get_peers/announce_peer)
run_dht_handle() {
    WORKDIR="$DHT_HANDLE_WORKDIR"
    DHT_NODE_ID_HEX="$DHT_HANDLE_NODE_ID"
    INFO_HASH_HEX="$DHT_HANDLE_INFO_HASH"
    local req_hex
    req_hex=$(dd bs=65536 count=1 2>/dev/null | bin_to_hex)
    [[ -z "$req_hex" ]] && exit 0
    benc_reset "$req_hex"
    benc_parse_node "" 1 || exit 0
    local y q t_hex t_len
    y=$(hex_to_str "${BENC_VAL[.y]:-}")
    [[ "$y" != "q" ]] && exit 0
    q=$(hex_to_str "${BENC_VAL[.q]:-}")
    t_hex="${BENC_VAL[.t]:-7368}"
    t_len=$(( ${#t_hex} / 2 ))

    local resp_hex=""
    case "$q" in
        ping)
            resp_hex="$(str_to_hex "d1:rd2:id20:")${DHT_NODE_ID_HEX}$(str_to_hex "e1:t${t_len}:")${t_hex}$(str_to_hex "1:y1:re")"
            ;;
        find_node)
            resp_hex="$(str_to_hex "d1:rd2:id20:")${DHT_NODE_ID_HEX}$(str_to_hex "5:nodes0:e1:t${t_len}:")${t_hex}$(str_to_hex "1:y1:re")"
            ;;
        get_peers)
            local q_ih="${BENC_VAL[.a.info_hash]:-}" vals_hex="" p_line p_ip p_pt vcnt=0
            if [[ "$q_ih" == "$INFO_HASH_HEX" && -f "$WORKDIR/peers/known" ]]; then
                while IFS= read -r p_line; do
                    p_ip="${p_line%:*}"; p_pt="${p_line##*:}"
                    if [[ "$p_ip" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
                        local ch=""
                        printf -v ch '%02x%02x%02x%02x%04x' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "$p_pt"
                        vals_hex+="$(str_to_hex "6:")${ch}"
                        vcnt=$(( vcnt + 1 ))
                        (( vcnt >= 20 )) && break
                    fi
                done < "$WORKDIR/peers/known"
            fi
            if (( vcnt > 0 )); then
                resp_hex="$(str_to_hex "d1:rd2:id20:")${DHT_NODE_ID_HEX}$(str_to_hex "5:token4:sh056:valuesl")${vals_hex}$(str_to_hex "ee1:t${t_len}:")${t_hex}$(str_to_hex "1:y1:re")"
            else
                resp_hex="$(str_to_hex "d1:rd2:id20:")${DHT_NODE_ID_HEX}$(str_to_hex "5:nodes0:5:token4:sh05e1:t${t_len}:")${t_hex}$(str_to_hex "1:y1:re")"
            fi
            ;;
        announce_peer)
            local a_ih="${BENC_VAL[.a.info_hash]:-}" a_port="${BENC_VAL[.a.port]:-0}"
            local sender="${SOCAT_PEERADDR:-}"
            if [[ "$a_ih" == "$INFO_HASH_HEX" && -n "$sender" && "$a_port" != "0" ]]; then
                printf '%s:%s\n' "$sender" "$a_port" >> "$WORKDIR/peers/known"
            fi
            resp_hex="$(str_to_hex "d1:rd2:id20:")${DHT_NODE_ID_HEX}$(str_to_hex "e1:t${t_len}:")${t_hex}$(str_to_hex "1:y1:re")"
            ;;
    esac
    [[ -n "$resp_hex" ]] && hex_to_bin "$resp_hex"
}

start_dht_responder() {
    (( ! LISTEN_ENABLED || ! ENABLE_DHT || TORRENT_PRIVATE || ! HAS_SOCAT )) && return 0
    local self_path
    self_path=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
    ln -sf "$self_path" "$WORKDIR/self.sh"
    local cmd="bash ${WORKDIR}/self.sh --_dht-handle ${WORKDIR} ${DHT_NODE_ID_HEX} ${INFO_HASH_HEX}"
    log_info "DHT responder (BEP 5): listening on UDP port $LISTEN_PORT (socat)..."
    socat "UDP4-RECVFROM:${LISTEN_PORT},reuseaddr,fork" "EXEC:${cmd}" 2>/dev/null &
}

# BEP 48: Tracker Scrape (--scrape <file.torrent>)
# BEP 15 scrape (action 2): prints one result line
udp_scrape() {
    local hostport="${1#udp://}"; hostport="${hostport%%/*}"
    local host="${hostport%:*}" port="${hostport##*:}"
    host="${host#\[}"; host="${host%\]}"
    if privacy_on; then
        printf '  %-45s  SKIPPED (UDP cannot use --proxy/--interface)\n' "$hostport"; return 1
    fi
    if [[ "$hostport" != *:* ]] || ! valid_endpoint "$host" "$port"; then
        printf '  %-45s  INVALID URL\n' "$hostport"; return 1
    fi
    local tx out="$WORKDIR/scrape_udp.bin" r=""
    tx=$(dd if=/dev/urandom bs=4 count=1 2>/dev/null | bin_to_hex)
    rm -f "$out"
    timeout 8 bash -c '
        send() { local h="$1" i o=""; for (( i=0; i<${#h}; i+=2 )); do o+="\\x${h:i:2}"; done; printf "%b" "$o" >&3; }
        recv() { dd bs=2048 count=1 <&3 2>/dev/null | od -An -tx1 -v | tr -d " \n"; }
        exec 3<>"/dev/udp/$1/$2" || exit 1
        send "000004172710198000000000$3"
        c=$(recv)
        [[ ${#c} -ge 32 && ${c:0:16} == "00000000$3" ]] || exit 1
        send "${c:16:16}00000002$3$4"
        recv > "$5"
    ' _ "$host" "$port" "$tx" "$INFO_HASH_HEX" "$out" 2>/dev/null
    [[ -f "$out" ]] && r=$(< "$out")
    rm -f "$out"
    if (( ${#r} < 40 )) || [[ "${r:0:16}" != "00000002$tx" ]]; then
        printf '  %-45s  FAILED\n' "$hostport"; return 1
    fi
    printf '  %-45s  seeders: %-6s leechers: %-6s completed: %s\n' "$hostport" \
        "$(hex_to_int "${r:16:8}")" "$(hex_to_int "${r:32:8}")" "$(hex_to_int "${r:24:8}")"
}

run_scrape() {
    load_torrent "$TORRENT_INPUT" || return 1
    WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/sharing_scrape.XXXXXX")
    trap 'rm -rf "$WORKDIR" 2>/dev/null || true' EXIT

    printf 'Torrent:   %s (v%s)\n' "$TORRENT_NAME" "$TORRENT_VERSION"
    printf 'InfoHash:  %s\n' "$INFO_HASH_HEX"
    (( ${#TRACKERS[@]} == 0 )) && { log_warn "No trackers in torrent"; return 1; }

    local ih_enc
    ih_enc=$(hex_urlencode "$INFO_HASH_HEX")

    local tr
    for tr in "${TRACKERS[@]}"; do
        if [[ "$tr" == udp://* ]]; then udp_scrape "$tr"; continue; fi
        [[ "$tr" != http://* && "$tr" != https://* ]] && continue
        # BEP 48: replace last "/announce" with "/scrape"
        local prefix="${tr%/announce*}"
        if [[ "$prefix" == "$tr" ]]; then
            printf '  %-45s  (scrape unsupported: no /announce)\n' "$tr"
            continue
        fi
        local suffix="${tr#${prefix}/announce}"
        local scrape_url="${prefix}/scrape${suffix}"
        local sep="?"; [[ "$scrape_url" == *"?"* ]] && sep="&"
        scrape_url="${scrape_url}${sep}info_hash=${ih_enc}"

        local is_https=0 rest
        if [[ "$scrape_url" == https://* ]]; then is_https=1; rest="${scrape_url#https://}"; else rest="${scrape_url#http://}"; fi
        local hostport="${rest%%/*}" path="/${rest#*/}"
        local host="$hostport" port=$(( is_https ? 443 : 80 ))
        if [[ "$hostport" == \[*\]* ]]; then
            host="${hostport#\[}"; host="${host%%\]*}"
            [[ "$hostport" == *\]:* ]] && port="${hostport##*\]:}"
        elif [[ "$hostport" == *:* ]]; then
            host="${hostport%:*}"; port="${hostport##*:}"
        fi

        local rf="$WORKDIR/scrape.bin"
        rm -f "$rf"
        http_get "$host" "$port" "$is_https" "$path" "" "$rf" 8 || rm -f "$rf"

        if [[ ! -s "$rf" ]]; then
            printf '  %-45s  FAILED\n' "$host:$port"
            continue
        fi
        local rhex sep_m="0d0a0d0a"
        rhex=$(bin_to_hex < "$rf"); rm -f "$rf"
        [[ "$rhex" != *"$sep_m"* ]] && { printf '  %-45s  INVALID\n' "$host:$port"; continue; }
        local hhex="${rhex%%$sep_m*}" bhex="${rhex#*$sep_m}"
        local hstr; hstr=$(hex_to_str "$hhex")
        [[ "${hstr,,}" == *transfer-encoding:*chunked* ]] && bhex=$(decode_chunked_hex "$bhex")
        # Parse scrape response: .files.<20-byte-info-hash>.complete / incomplete / downloaded
        benc_reset "$bhex"
        # Note: .files key is raw 20-byte info_hash; extract via hex_to_str or direct scan
        if benc_parse_node "" 1; then
            local comp="?" incomp="?" dl="?" k
            for k in "${!BENC_VAL[@]}"; do
                [[ "$k" == .files.*.complete ]] && comp="${BENC_VAL[$k]}"
                [[ "$k" == .files.*.incomplete ]] && incomp="${BENC_VAL[$k]}"
                [[ "$k" == .files.*.downloaded ]] && dl="${BENC_VAL[$k]}"
            done
            printf '  %-45s  seeders: %-6s leechers: %-6s completed: %s\n' "$host:$port" "$comp" "$incomp" "$dl"
        else
            printf '  %-45s  PARSE ERROR\n' "$host:$port"
        fi
    done
    return 0
}

# ==============================================================================
# Interactive Pure-Bash ANSI TUI (--tui, Zero Dependencies beyond coreutils stty)
# ==============================================================================

tui_init_theme() {
    local term="${TERM:-dumb}"
    # 1. Color tier detection: 0 (mono) | 16 (standard ANSI) | 256 (rich palette)
    if (( TUI_NO_COLOR )) || [[ -n "${NO_COLOR:-}" ]] || [[ "$term" =~ ^(dumb|vt100|vt102|unknown)$ ]]; then
        T_COLOR=0
    elif [[ "${COLORTERM:-}" =~ (truecolor|24bit) ]] || [[ "$term" =~ (256color|kitty|alacritty|wezterm|foot|ghostty|tmux|screen-256) ]]; then
        T_COLOR=256
    else
        T_COLOR=16
    fi

    # 2. Unicode vs ASCII fallback (for linux console, vt100/vt220, non-UTF-8 locales, or --ascii)
    if (( TUI_FORCE_ASCII )) || [[ "$term" =~ ^(dumb|vt100|vt102|vt220|linux|cons25|sun|unknown)$ ]] \
       || [[ "${ORIG_LOCALE,,}" != *utf* ]]; then
        T_ASCII=1
    else
        T_ASCII=0
    fi

    # 3. Assign ANSI color codes (using richer, less pale emerald green: 34/40 in 256-color, 32 in 16-color!)
    if (( T_COLOR == 0 )); then
        C_RST=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=""
        C_HDR=$'\033[7m'; C_FTR=$'\033[7m'; C_TAB=$'\033[7m'; C_SEL=$'\033[7m'
        C_BOX=""; C_GRN=""; C_GRN_B=$'\033[1m'; C_YEL=""; C_CYN=""; C_MAG=""; C_RED=""; C_WHT=""
    elif (( T_COLOR == 16 )); then
        C_RST=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
        C_HDR=$'\033[1;44;37m'; C_FTR=$'\033[7m'; C_TAB=$'\033[1;44;37m'; C_SEL=$'\033[7m'
        C_BOX=$'\033[36m'; C_GRN=$'\033[32m'; C_GRN_B=$'\033[1;32m'
        C_YEL=$'\033[33m'; C_CYN=$'\033[36m'; C_MAG=$'\033[35m'; C_RED=$'\033[31m'; C_WHT=$'\033[37m'
    else
        C_RST=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[38;5;242m'
        C_HDR=$'\033[1;48;5;26;38;5;231m'; C_FTR=$'\033[48;5;236;38;5;252m'
        C_TAB=$'\033[1;48;5;27;38;5;231m'; C_SEL=$'\033[7m'
        C_BOX=$'\033[38;5;33m'
        C_GRN=$'\033[38;5;34m'      # Deep rich emerald green (not pale!)
        C_GRN_B=$'\033[1;38;5;40m'  # Vibrant saturated green for progress bar
        C_YEL=$'\033[38;5;214m'; C_CYN=$'\033[38;5;38m'; C_MAG=$'\033[38;5;170m'
        C_RED=$'\033[38;5;196m'; C_WHT=$'\033[38;5;255m'
    fi

    # 4. Assign box-drawing & progress glyphs
    if (( T_ASCII )); then
        G_TL="+"; G_TR="+"; G_BL="+"; G_BR="+"; G_H="-"; G_V="|"
        G_BAR_F="#"; G_BAR_E="-"; G_MAP_H="#"; G_MAP_W="="; G_MAP_M="."; G_MAP_S=" "
        G_DL="D:"; G_UL="U:"; G_ST_DL="*"; G_ST_PA="||"; G_ST_OK="OK"; G_INF="inf"
    else
        G_TL="╭"; G_TR="╮"; G_BL="╰"; G_BR="╯"; G_H="─"; G_V="│"
        G_BAR_F="━"; G_BAR_E="─"; G_MAP_H="█"; G_MAP_W="▓"; G_MAP_M="░"; G_MAP_S="·"
        G_DL="▼"; G_UL="▲"; G_ST_DL="●"; G_ST_PA="❚❚"; G_ST_OK="✔"; G_INF="∞"
    fi
}

tui_enter() {
    (( ! TUI_MODE )) && return 0
    # Graceful fallback on dumb terminals or non-TTY stderr
    if [[ "${TERM:-dumb}" == "dumb" ]] || [[ ! -t 2 ]]; then
        log_warn "Terminal '${TERM:-dumb}' does not support full-screen TUI; falling back to plain CLI."
        TUI_MODE=0
        return 0
    fi
    tui_init_theme
    TUI_ACTIVE=1
    : > "$WORKDIR/tui.log"
    # Isolate terminal stderr on a dedicated FD (>=10) and silence fd 2 for all background workers
    exec {TUI_FD}>&2 2>/dev/null
    # Enter alt-screen, hide cursor, disable auto-wrap, disable mouse & alt-scroll, enable Kitty alternate-key reporting
    printf '\033[?1049h\033[?25l\033[?7l\033[?1000l\033[?1002l\033[?1003l\033[?1006l\033[?1007l\033[>4u\033[2J\033[H' >&"$TUI_FD"
    stty -echo -icanon min 0 time 0 </dev/tty 2>/dev/null || true
}

tui_leave() {
    (( ! TUI_ACTIVE )) && return 0
    TUI_ACTIVE=0
    stty echo icanon </dev/tty 2>/dev/null || true
    # Pop Kitty keyboard mode, re-enable auto-wrap, show cursor, leave alt screen
    printf '\033[<u\033[?7h\033[?25h\033[?1049l' >&"$TUI_FD"
    if (( TUI_FD > 2 )); then
        exec 2>&"$TUI_FD" {TUI_FD}>&-
        TUI_FD=2
    fi
}

tui_repeat() {
    local ch="$1" n="$2" out="" i
    for (( i = 0; i < n; i++ )); do out+="$ch"; done
    printf '%s' "$out"
}

# Append one positioned row ($1 = 1-based row number, $2 = formatted line) to TUI_FRAME
TUI_FRAME=""
tui_row() {
    local r="$1" content="$2"
    local _pos
    printf -v _pos '\033[%d;1H' "$r"
    TUI_FRAME+="${_pos}${content}"$'\033[0m\033[K'
}

# Prettier rounded-box ANSI TUI with 4 FPS refresh, Peak Speed, Client Names & Peer Flags
PEAK_DL_SPD=0
tui_draw() {
    local have="$1" total="$2" dl_spd="$3" ul_spd="$4" active_p="$5" cur_dl="$6" cur_ul="$7"
    (( dl_spd > PEAK_DL_SPD )) && PEAK_DL_SPD=$dl_spd
    local rows=24 cols=80
    read -r rows cols < <(stty size </dev/tty 2>/dev/null || echo "24 80")
    (( cols < 64 )) && cols=64
    (( rows < 18 )) && rows=18

    local pct10=$(( total > 0 ? have * 1000 / total : 1000 ))
    local pct_w=$(( pct10 / 10 )) pct_f=$(( pct10 % 10 ))
    local disp_total=$(( REAL_TOTAL_LENGTH > 0 ? REAL_TOTAL_LENGTH : TOTAL_LENGTH ))
    local disp_have=$(( total > 0 ? disp_total * have / total : disp_total ))
    (( disp_have > disp_total )) && disp_have=$disp_total
    local wire_have=$(( have * PIECE_LENGTH ))
    (( wire_have > TOTAL_LENGTH )) && wire_have=$TOTAL_LENGTH
    local rem_bytes=$(( TOTAL_LENGTH - wire_have ))
    local eta_s=-1
    (( dl_spd > 0 )) && eta_s=$(( rem_bytes / dl_spd ))

    local state_str="${G_ST_DL} DOWNLOADING" state_col="$C_CYN"
    if (( TUI_PAUSED )); then state_str="${G_ST_PA} PAUSED"; state_col="$C_YEL"
    elif (( have >= total )); then state_str="${G_ST_OK} SEEDING"; state_col="$C_GRN_B"
    fi

    local seq_lbl="Rarest-First"
    (( SEQUENTIAL )) && seq_lbl="Sequential"
    local lim_dl="$G_INF"; (( MAX_DL_KBS > 0 )) && lim_dl="${MAX_DL_KBS} KiB/s"
    local known_cnt banned_cnt
    known_cnt=$(wc -l < "$WORKDIR/peers/known" 2>/dev/null || echo 0)
    banned_cnt=$(wc -l < "$WORKDIR/peers/banned" 2>/dev/null || echo 0)

    local badges="v$TORRENT_VERSION"
    [[ "$TORRENT_VERSION" == "hybrid" ]] && badges="v1+v2"
    [[ "$ENCRYPT_MODE" != "off" ]] && badges+=" ENC:$ENCRYPT_MODE"
    (( ENABLE_DHT )) && badges+=" DHT"
    (( ENABLE_PEX )) && badges+=" PEX"
    (( ENABLE_UTP )) && badges+=" uTP"
    (( LISTEN_ENABLED )) && badges+=" LISTEN"

    local bar_w=$(( cols - 28 ))
    (( bar_w < 12 )) && bar_w=12
    (( bar_w > 60 )) && bar_w=60
    local filled=$(( pct_w * bar_w / 100 ))
    local empty=$(( bar_w - filled ))
    local hline
    hline=$(tui_repeat "$G_H" "$(( cols - 2 ))")

    TUI_FRAME=""
    local row=1 _ln

    # Top title bar
    printf -v _ln '%s  SHaring v%s  %s  %-*s%s' \
        "$C_HDR" "$VERSION" "$G_V" "$(( cols - 22 ))" "$badges  ($THREADS threads)" "$C_RST"
    tui_row $(( row++ )) "$_ln"

    # Torrent card with adaptive borders (Unicode or ASCII)
    tui_row $(( row++ )) "${C_BOX}${G_TL}${hline}${G_TR}${C_RST}"

    printf -v _ln '%s%s%s %s%-42s%s  %s%s%s%s' \
        "$C_BOX" "$G_V" "$C_RST" "$C_BOLD$C_WHT" "${TORRENT_NAME:0:42}" "$C_RST" "$C_BOLD" "$state_col" "$state_str" "$C_RST"
    tui_row $(( row++ )) "$_ln"

    printf -v _ln '%s%s%s %sHash:%s %s%s%s  %sMode:%s %s  %sLimit:%s %s' \
        "$C_BOX" "$G_V" "$C_RST" "$C_DIM" "$C_RST" "$C_WHT" "$INFO_HASH_HEX" "$C_RST" "$C_DIM" "$C_RST" "$seq_lbl" "$C_DIM" "$C_RST" "$lim_dl"
    tui_row $(( row++ )) "$_ln"

    printf -v _ln '%s%s%s %s%s%s%s%s  %s%3d.%d%%%s %s(%d/%d pcs)%s' \
        "$C_BOX" "$G_V" "$C_RST" "$C_GRN_B" "$(tui_repeat "$G_BAR_F" "$filled")" "$C_DIM" "$(tui_repeat "$G_BAR_E" "$empty")" "$C_RST" \
        "$C_BOLD$C_WHT" "$pct_w" "$pct_f" "$C_RST" "$C_DIM" "$have" "$total" "$C_RST"
    tui_row $(( row++ )) "$_ln"

    printf -v _ln '%s%s%s %s%s %-11s%s %s(peak %-10s tot %-9s)%s  %s%s %-11s%s %s(tot %-8s)%s' \
        "$C_BOX" "$G_V" "$C_RST" "$C_BOLD$C_CYN" "$G_DL" "$(format_bytes "$dl_spd")/s" "$C_RST" \
        "$C_DIM" "$(format_bytes "$PEAK_DL_SPD")/s" "$(format_bytes "$cur_dl")" "$C_RST" \
        "$C_BOLD$C_MAG" "$G_UL" "$(format_bytes "$ul_spd")/s" "$C_RST" "$C_DIM" "$(format_bytes "$cur_ul")" "$C_RST"
    tui_row $(( row++ )) "$_ln"

    printf -v _ln '%s%s%s %sSize:%s %s / %s   %sETA:%s %s%s%s   %sPeers:%s %s%d%s active / %d known / %s%d%s banned' \
        "$C_BOX" "$G_V" "$C_RST" "$C_DIM" "$C_RST" "$(format_bytes "$disp_have")" "$(format_bytes "$disp_total")" \
        "$C_YEL" "$C_RST" "$C_BOLD$C_YEL" "$(format_eta "$eta_s")" "$C_RST" \
        "$C_DIM" "$C_RST" "$C_GRN_B" "$active_p" "$C_RST" "$known_cnt" "$C_RED" "$banned_cnt" "$C_RST"
    tui_row $(( row++ )) "$_ln"

    # Piece map (rich deep emerald green for done!)
    local map_w=$(( cols - 16 ))
    (( map_w > 84 )) && map_w=84
    (( map_w > NUM_PIECES && NUM_PIECES > 0 )) && map_w=$NUM_PIECES
    local pmap="" mi p_idx
    for (( mi = 0; mi < map_w; mi++ )); do
        p_idx=$(( mi * NUM_PIECES / map_w ))
        if [[ -f "$WORKDIR/pieces/have/$p_idx" ]]; then pmap+="${C_GRN}${G_MAP_H}${C_RST}"
        elif [[ -d "$WORKDIR/pieces/lock/$p_idx" || -d "$WORKDIR/pieces/wip/$p_idx" ]]; then pmap+="${C_YEL}${G_MAP_W}${C_RST}"
        elif ! is_piece_wanted "$p_idx"; then pmap+="${C_DIM}${G_MAP_S}${C_RST}"
        else pmap+="${C_DIM}${G_MAP_M}${C_RST}"; fi
    done
    tui_row $(( row++ )) "${C_BOX}${G_V}${C_RST} ${C_DIM}Map:${C_RST} ${pmap}"
    tui_row $(( row++ )) "${C_BOX}${G_BL}${hline}${G_BR}${C_RST}"

    # Tabs header + context-sensitive hint (Flags ONLY on Peers tab!)
    local t1=" 1:Peers " t2=" 2:Files " t3=" 3:Logs " tab_hint=""
    (( TUI_TAB == 1 )) && { t1="${C_TAB} 1:Peers ${C_RST}"; tab_hint="Flags: D/d=DL U/u=UL E/e=Enc I=In H=Fast X=Ext P=uTP S=Seed"; }
    (( TUI_TAB == 2 )) && { t2="${C_TAB} 2:Files ${C_RST}"; tab_hint=":select <all|0,2|*.ext>   [j/k/Arrows]Scroll"; }
    (( TUI_TAB == 3 )) && { t3="${C_TAB} 3:Logs ${C_RST}";  tab_hint=":clear  :help  :info"; }
    tui_row $(( row++ )) " ${t1}  ${t2}  ${t3}   ${C_DIM}${tab_hint}${C_RST}"

    local footer_row=$rows
    local max_body_row=$(( footer_row - 1 ))

    if (( TUI_TAB == 1 )); then
        printf -v _ln ' %s%-21s %-17s %-7s %-5s %-11s %-11s %-9s %-9s%s' \
            "$C_BOLD$C_BOX" "PEER ADDRESS" "CLIENT" "FLAGS" "AVAIL" "DL/s" "UL/s" "DL TOT" "UL TOT" "$C_RST"
        tui_row $(( row++ )) "$_ln"
        # Show connected peers FIRST (with client & speed), then Connecting... peers below!
        local af ptag p_addr p_cli p_fl p_dl p_ul p_pc p_bps p_cts p_pid p_ubps any_p=0
        local -a conn_tags=() pend_tags=()
        for af in "$WORKDIR"/peers/active/*; do
            [[ -f "$af" ]] || continue
            ptag="${af##*/}"
            if [[ -f "$WORKDIR/peers/info/$ptag" ]]; then conn_tags+=("$ptag")
            else pend_tags+=("$ptag"); fi
        done
        for ptag in "${conn_tags[@]}" "${pend_tags[@]}"; do
            (( row > max_body_row )) && break
            p_addr="${ptag//_/:}"; p_cli="Connecting..."; p_fl="-"; p_dl=0; p_ul=0; p_pc=0; p_bps=0; p_ubps=0
            if [[ -f "$WORKDIR/peers/info/$ptag" ]]; then
                IFS='|' read -r p_addr p_cli p_fl p_dl p_ul p_pc p_bps p_cts p_pid p_ubps < "$WORKDIR/peers/info/$ptag" 2>/dev/null || true
            fi
            local fl_col="$C_WHT"
            [[ "$p_fl" == *D* ]] && fl_col="$C_CYN"
            [[ "$p_fl" == *U* ]] && fl_col="$C_MAG"
            [[ "$p_fl" == *E* ]] && fl_col="$C_GRN_B"
            [[ "$p_fl" == *S* ]] && fl_col="$C_YEL"
            local av_pct=0
            (( NUM_PIECES > 0 )) && av_pct=$(( p_pc * 100 / NUM_PIECES ))
            printf -v _ln ' %-21s %s%-17s%s %s%s%-7s%s %3d%%  %s%-11s%s %s%-11s%s %s%-9s %-9s%s' \
                "${p_addr:0:21}" "$C_WHT" "${p_cli:0:17}" "$C_RST" "$C_BOLD" "$fl_col" "${p_fl:0:7}" "$C_RST" "$av_pct" \
                "$C_BOLD$C_CYN" "$(format_bytes "${p_bps:-0}")/s" "$C_RST" \
                "$C_BOLD$C_MAG" "$(format_bytes "${p_ubps:-0}")/s" "$C_RST" \
                "$C_DIM" "$(format_bytes "$p_dl")" "$(format_bytes "$p_ul")" "$C_RST"
            tui_row $(( row++ )) "$_ln"
            any_p=1
        done
        if (( ! any_p && row <= max_body_row )); then
            tui_row $(( row++ )) " ${C_DIM}(searching for peers via trackers / DHT / PEX...)${C_RST}"
        fi
    elif (( TUI_TAB == 2 )); then
        printf -v _ln ' %s%-4s %-4s %-4s %-5s %-15s %-10s %s%s' "$C_BOLD$C_BOX" "ID" "SEL" "PRIO" "STATE" "PROGRESS" "SIZE" "PATH" "$C_RST"
        tui_row $(( row++ )) "$_ln"
        local fi sel_mark sel_col pr_lbl pr_col f_st f_stcol f_pct f_len f_off p0 p1 p_tot p_have p_wip p_step pi f_bf f_be f_bar skipped=0
        (( TUI_FILE_SCROLL < 0 )) && TUI_FILE_SCROLL=0
        for (( fi = 0; fi < NUM_FILES && row <= max_body_row; fi++ )); do
            (( FILE_IS_PAD[fi] )) && continue
            if (( skipped < TUI_FILE_SCROLL )); then
                skipped=$(( skipped + 1 ))
                continue
            fi
            f_len="${FILE_LENGTHS[fi]}"
            f_off="${FILE_OFFSETS[fi]}"
            if (( FILE_SELECTED[fi] )); then sel_mark="[x]"; sel_col="$C_GRN_B"; else sel_mark="[ ]"; sel_col="$C_DIM"; fi
            case "${FILE_PRIORITY[fi]:-2}" in
                0) pr_lbl="SK"; pr_col="$C_DIM" ;;
                1) pr_lbl="LO"; pr_col="$C_DIM" ;;
                3) pr_lbl="HI"; pr_col="$C_YEL" ;;
                *) pr_lbl="--"; pr_col="$C_WHT" ;;
            esac

            # Compute per-file piece completion & state
            if (( f_len == 0 || PIECE_LENGTH == 0 )); then
                f_pct=100; p_wip=0
            else
                p0=$(( f_off / PIECE_LENGTH ))
                p1=$(( (f_off + f_len - 1) / PIECE_LENGTH ))
                p_tot=$(( p1 - p0 + 1 ))
                p_have=0; p_wip=0; p_step=1
                (( p_tot > 400 )) && p_step=$(( p_tot / 200 ))
                local p_checked=0
                for (( pi = p0; pi <= p1; pi += p_step )); do
                    p_checked=$(( p_checked + 1 ))
                    if [[ -f "$WORKDIR/pieces/have/$pi" ]]; then p_have=$(( p_have + 1 ))
                    elif (( ! p_wip )) && [[ -d "$WORKDIR/pieces/wip/$pi" || -d "$WORKDIR/pieces/lock/$pi" ]]; then p_wip=1
                    fi
                done
                f_pct=$(( p_checked > 0 ? p_have * 100 / p_checked : 0 ))
            fi

            if (( ! FILE_SELECTED[fi] )); then f_st="SKIP"; f_stcol="$C_DIM"
            elif (( f_pct >= 100 )); then f_st="DONE"; f_stcol="$C_GRN_B"
            elif (( p_wip || f_pct > 0 )); then f_st="DL"; f_stcol="$C_CYN"
            else f_st="WAIT"; f_stcol="$C_YEL"
            fi

            f_bf=$(( f_pct * 8 / 100 ))
            f_be=$(( 8 - f_bf ))
            f_bar="[${C_GRN}$(tui_repeat "$G_MAP_H" "$f_bf")${C_DIM}$(tui_repeat "$G_MAP_M" "$f_be")${C_RST}]"
            printf -v _ln ' %-4d %s%-4s%s %s%-4s%s %s%-5s%s %s %3d%%  %-10s %s' \
                "$fi" "$sel_col" "$sel_mark" "$C_RST" "$pr_col" "$pr_lbl" "$C_RST" "$f_stcol" "$f_st" "$C_RST" \
                "$f_bar" "$f_pct" "$(format_bytes "$f_len")" "${FILE_PATHS[fi]#${OUT_DIR%/}/}"
            tui_row $(( row++ )) "$_ln"
        done
    else
        local body_rows=$(( max_body_row - row + 1 ))
        (( body_rows < 1 )) && body_rows=1
        local log_line lc
        while IFS= read -r log_line; do
            (( row > max_body_row )) && break
            lc="$C_WHT"
            [[ "$log_line" == *"[OK]"* ]] && lc="$C_GRN_B"
            [[ "$log_line" == *"[WARN]"* ]] && lc="$C_YEL"
            [[ "$log_line" == *"[ERR]"* ]] && lc="$C_RED"
            [[ "$log_line" == *"[INFO]"* ]] && lc="$C_CYN"
            tui_row $(( row++ )) " ${lc}${log_line}${C_RST}"
        done < <(tail -n "$body_rows" "$WORKDIR/tui.log" 2>/dev/null)
    fi

    while (( row <= max_body_row )); do
        tui_row $(( row++ )) ""
    done

    # Footer hotkeys bar (or temporary command feedback) pinned to exact bottom row
    local ftr_txt="[p]Pause  [1/2/3/Tab]Tabs  [s]Seq/Rarest  [+/-]DL  [a]Announce  [:/M-x]Cmd  [q]Quit"
    local now_ts
    now_ts=$(date +%s)
    if [[ -n "$TUI_CMD_MSG" ]] && (( now_ts - TUI_CMD_MSG_TS < 4 )); then
        ftr_txt="$TUI_CMD_MSG"
    fi
    printf -v _ln '%s %-*s %s' "$C_FTR" "$(( cols - 2 ))" "${ftr_txt:0:$(( cols - 2 ))}" "$C_RST"
    tui_row "$footer_row" "$_ln"
    printf '%s' "$TUI_FRAME" >&"$TUI_FD"
}

# ==============================================================================
# Vim/Emacs-style Interactive Command Palette (: / M-x)
# ==============================================================================

tui_cmd_set_msg() {
    TUI_CMD_MSG="$1"
    TUI_CMD_MSG_TS=$(date +%s)
}

# Drain a complete ESC/CSI/SS3/mouse escape sequence so mouse wheel or stray keys NEVER leak into key handlers!
# Sets REPLY to: ESC | UP | DOWN | PGUP | PGDN | ALT_X | OTHER
tui_drain_esc() {
    local s1="" s2="" c="" seq="" i
    IFS= read -rsn1 -t 0.03 s1 </dev/tty 2>/dev/null || s1=""
    if [[ -z "$s1" ]]; then REPLY="ESC"; return 0; fi
    if [[ "$s1" == "[" ]]; then
        for (( i = 0; i < 32; i++ )); do
            c=""
            IFS= read -rsn1 -t 0.02 c </dev/tty 2>/dev/null || break
            seq+="$c"
            # CSI final byte is in 0x40..0x7E (@..~)
            if [[ "$c" == [@-~] ]]; then
                # X10 mouse report (\033[M + 3 coordinate bytes)
                if [[ "$seq" == "M" ]]; then
                    IFS= read -rsn3 -t 0.02 _ </dev/tty 2>/dev/null || true
                fi
                break
            fi
        done
        # Kitty Keyboard Protocol (CSI <cp>[:<sh>[:<base>]][;<mod>]u) -> layout-independent physical key for ANY keyboard layout!
        if [[ "$seq" == *u ]]; then
            local body="${seq%u}" kpart mpart="" mod=1 cp="" sh="" base="" eff=""
            kpart="${body%%;*}"
            [[ "$body" == *";"* ]] && mpart="${body#*;}"
            mpart="${mpart%%:*}"
            [[ "$mpart" =~ ^[0-9]+$ ]] && mod=$mpart
            IFS=':' read -r cp sh base <<< "$kpart"
            eff="${base:-$cp}"
            if [[ "$sh" =~ ^[0-9]+$ ]] && (( sh >= 32 && sh <= 126 && ((mod - 1) & 1) )); then
                eff="$sh"
            fi
            if [[ "$eff" =~ ^[0-9]+$ ]]; then
                if (( eff == 27 )); then REPLY="ESC"; return 0
                elif (( eff == 13 )); then REPLY=$'KEY:\n'; return 0
                elif (( eff == 9 )); then REPLY=$'KEY:\t'; return 0
                elif (( eff >= 32 && eff <= 126 )); then
                    local _oct _kch
                    printf -v _oct '%03o' "$eff"
                    printf -v _kch '%b' "\\0$_oct"
                    if (( ((mod - 1) & 1) )) && [[ "$_kch" == [a-z] ]]; then _kch="${_kch^^}"; fi
                    if (( ((mod - 1) & 2) )) && [[ "$_kch" == "x" || "$_kch" == "X" ]]; then
                        REPLY="ALT_X"; return 0
                    fi
                    REPLY="KEY:${_kch}"; return 0
                fi
            fi
            REPLY="OTHER"; return 0
        fi
        case "$seq" in
            A)   REPLY="UP" ;;
            B)   REPLY="DOWN" ;;
            5~)  REPLY="PGUP" ;;
            6~)  REPLY="PGDN" ;;
            *)   REPLY="OTHER" ;;
        esac
        return 0
    elif [[ "$s1" == "O" ]]; then
        IFS= read -rsn1 -t 0.02 s2 </dev/tty 2>/dev/null || s2=""
        case "$s2" in
            A) REPLY="UP" ;;
            B) REPLY="DOWN" ;;
            *) REPLY="OTHER" ;;
        esac
        return 0
    elif [[ "$s1" == "x" || "$s1" == "X" ]]; then
        REPLY="ALT_X"; return 0
    elif [[ "$s1" == $'\xd0' || "$s1" == $'\xd1' ]]; then
        IFS= read -rsn1 -t 0.02 s2 </dev/tty 2>/dev/null || s2=""
        [[ "${s1}${s2}" == $'\xd1\x87' || "${s1}${s2}" == $'\xd0\xa7' ]] && { REPLY="ALT_X"; return 0; }
    fi
    REPLY="OTHER"
}

# Layout-independent hotkey reader (handles multi-byte UTF-8 under LC_ALL=C and maps RU ЙЦУКЕН -> physical QWERTY keys!)
# Usage: tui_read_key [timeout_sec]  -> sets REPLY, returns 0 if key read, 1 on timeout/EOF
tui_read_key() {
    local tout="${1:-}" k1="" k2=""
    if [[ -n "$tout" ]]; then
        IFS= read -rsn1 -t "$tout" k1 </dev/tty 2>/dev/null || { REPLY=""; return 1; }
    else
        IFS= read -rsn1 k1 </dev/tty 2>/dev/null || { REPLY=""; return 1; }
    fi
    # Check for multi-byte UTF-8 lead byte (LC_ALL=C reads 1 raw byte at a time)
    local b1=0
    [[ -n "$k1" ]] && printf -v b1 '%d' "'$k1"
    if (( b1 >= 192 && b1 <= 223 )); then
        IFS= read -rsn1 -t 0.02 k2 </dev/tty 2>/dev/null || k2=""
        case "${k1}${k2}" in
            $'\xd0\xb9') REPLY="q" ;; $'\xd0\x99') REPLY="Q" ;; # й / Й
            $'\xd0\xb7') REPLY="p" ;; $'\xd0\x97') REPLY="P" ;; # з / З
            $'\xd1\x8b') REPLY="s" ;; $'\xd0\xab') REPLY="S" ;; # ы / Ы (RU)
            $'\xd1\x96') REPLY="s" ;; $'\xd0\x86') REPLY="S" ;; # і / І (UK/BE)
            $'\xd1\x84') REPLY="a" ;; $'\xd0\xa4') REPLY="A" ;; # ф / Ф
            $'\xd0\xbe') REPLY="j" ;; $'\xd0\x9e') REPLY="J" ;; # о / О
            $'\xd0\xbb') REPLY="k" ;; $'\xd0\x9b') REPLY="K" ;; # л / Л
            $'\xd0\xb8') REPLY="b" ;; $'\xd0\x98') REPLY="B" ;; # и / И
            $'\xd1\x82') REPLY="n" ;; $'\xd0\xa2') REPLY="N" ;; # т / Т
            $'\xd1\x87') REPLY="x" ;; $'\xd0\xa7') REPLY="X" ;; # ч / Ч
            $'\xd0\xbf') REPLY="g" ;; $'\xd0\x9f') REPLY="G" ;; # п / П
            $'\xd0\x96') REPLY=":" ;;                           # Ж (Shift+; -> :)
            *) REPLY="${k1}${k2}" ;;
        esac
        return 0
    elif (( b1 >= 224 && b1 <= 239 )); then
        IFS= read -rsn2 -t 0.02 _ </dev/tty 2>/dev/null || true
        REPLY=""; return 0
    elif (( b1 >= 240 )); then
        IFS= read -rsn3 -t 0.02 _ </dev/tty 2>/dev/null || true
        REPLY=""; return 0
    fi
    REPLY="$k1"
    return 0
}

# Interactive prompt on bottom row with History (Up/Down, C-p/C-n), Tab completion, C-u/C-w
# Sets REPLY to entered command string; returns 0 on Enter, 1 on Esc/Ctrl-C
tui_read_cmd() {
    local prompt_ch="$1"
    local cmds_list="$2"   # space-separated list of commands for Tab completion
    local rows=24 cols=80
    read -r rows cols < <(stty size </dev/tty 2>/dev/null || echo "24 80")
    local buf="" hint="" hist_idx=${#TUI_CMD_HIST[@]}
    local ch seq

    # Render helper for bottom prompt row
    _tui_render_prompt() {
        local maxw=$(( cols - 3 ))
        local disp="${prompt_ch}${buf}"
        [[ -n "$hint" ]] && disp+="  ${C_DIM}[${hint}]${C_RST}"
        printf '\033[%d;1H%s %s%s\033[K\033[%d;%dH\033[?25h' \
            "$rows" "$C_FTR" "${prompt_ch}${buf:0:$maxw}" \
            "${hint:+  [${hint:0:40}]}${C_RST}" \
            "$rows" "$(( 2 + ${#prompt_ch} + ${#buf} ))" >&"$TUI_FD"
    }

    # Temporarily pop Kitty key mode during text command entry, restore on exit
    printf '\033[<u' >&"$TUI_FD"
    _tui_render_prompt
    while true; do
        ch=""
        IFS= read -rsn1 ch </dev/tty 2>/dev/null || { printf '\033[?25l\033[>4u' >&"$TUI_FD"; REPLY=""; return 1; }
        hint=""
        case "$ch" in
            ""|$'\n'|$'\r')
                printf '\033[?25l\033[>4u' >&"$TUI_FD"
                REPLY="$buf"
                if [[ -n "$buf" ]]; then
                    local last_h="${TUI_CMD_HIST[${#TUI_CMD_HIST[@]}-1]:-}"
                    [[ "$buf" != "$last_h" ]] && TUI_CMD_HIST+=("$buf")
                fi
                return 0 ;;
            $'\003') # Ctrl-C
                printf '\033[?25l\033[>4u' >&"$TUI_FD"; REPLY=""; return 1 ;;
            $'\033') # Esc, arrow sequence, or mouse noise (fully drained!)
                tui_drain_esc
                if [[ "$REPLY" == "UP" ]]; then # Up arrow -> older history
                    if (( hist_idx > 0 )); then
                        hist_idx=$(( hist_idx - 1 ))
                        buf="${TUI_CMD_HIST[hist_idx]}"
                    fi
                elif [[ "$REPLY" == "DOWN" ]]; then # Down arrow -> newer history
                    if (( hist_idx + 1 < ${#TUI_CMD_HIST[@]} )); then
                        hist_idx=$(( hist_idx + 1 ))
                        buf="${TUI_CMD_HIST[hist_idx]}"
                    else
                        hist_idx=${#TUI_CMD_HIST[@]}
                        buf=""
                    fi
                elif [[ "$REPLY" == "ESC" ]]; then
                    printf '\033[?25l\033[>4u' >&"$TUI_FD"; REPLY=""; return 1
                fi ;;
            $'\020') # Ctrl-P (Emacs prev history)
                if (( hist_idx > 0 )); then
                    hist_idx=$(( hist_idx - 1 ))
                    buf="${TUI_CMD_HIST[hist_idx]}"
                fi ;;
            $'\016') # Ctrl-N (Emacs next history)
                if (( hist_idx + 1 < ${#TUI_CMD_HIST[@]} )); then
                    hist_idx=$(( hist_idx + 1 ))
                    buf="${TUI_CMD_HIST[hist_idx]}"
                else
                    hist_idx=${#TUI_CMD_HIST[@]}
                    buf=""
                fi ;;
            $'\177'|$'\010') # Backspace
                [[ -n "$buf" ]] && buf="${buf%?}" ;;
            $'\025') # Ctrl-U clear line
                buf="" ;;
            $'\027') # Ctrl-W delete word
                buf="${buf% }"
                if [[ "$buf" == *" "* ]]; then buf="${buf% *} "; else buf=""; fi ;;
            $'\t') # Tab completion on command name
                if [[ "$buf" != *" "* ]]; then
                    local c matches=()
                    for c in $cmds_list; do
                        [[ "$c" == "$buf"* ]] && matches+=("$c")
                    done
                    if (( ${#matches[@]} == 1 )); then
                        buf="${matches[0]} "
                    elif (( ${#matches[@]} > 1 )); then
                        # Compute longest common prefix
                        local lcp="${matches[0]}" m
                        for m in "${matches[@]:1}"; do
                            while [[ "$m" != "$lcp"* && -n "$lcp" ]]; do lcp="${lcp%?}"; done
                        done
                        buf="$lcp"
                        hint="${matches[*]}"
                    fi
                fi ;;
            *)
                # Printable ASCII/UTF-8 char
                [[ "$ch" != [$'\000'-$'\037'] ]] && buf+="$ch" ;;
        esac
        _tui_render_prompt
    done
}

# Interactive Vim-style scrollable :help [topic] overlay (also triggered by '?')
tui_show_help() {
    local topic="${1:-}"
    local -a hlines=(
        "${C_BOLD}${C_BOX}HOTKEYS (Single-Torrent TUI)${C_RST}"
        "  ${C_WHT}1 / 2 / 3 / Tab${C_RST}      Switch tabs: Peers / Files / Logs"
        "  ${C_WHT}p / Space${C_RST}            Pause / Resume download"
        "  ${C_WHT}s${C_RST}                    Toggle Sequential / Rarest-First piece selection"
        "  ${C_WHT}+ / -${C_RST}                Increase / Decrease download speed limit (+/- 100 KiB/s)"
        "  ${C_WHT}a${C_RST}                    Trigger manual tracker re-announce"
        "  ${C_WHT}j / k / Arrows${C_RST}       Scroll file list (in Files tab)"
        "  ${C_WHT}:  or  Alt-x (M-x)${C_RST}   Open Vim/Emacs command palette"
        "  ${C_WHT}?${C_RST}                    Open this help screen"
        "  ${C_WHT}q${C_RST}                    Save .resume & quit"
        ""
        "${C_BOLD}${C_BOX}COMMAND PALETTE (: / Alt-x)${C_RST}"
        "  ${C_WHT}Tab${C_RST}                  Autocomplete command name (shows matches)"
        "  ${C_WHT}Up / Down / C-p C-n${C_RST}  Browse command history"
        "  ${C_WHT}C-w / C-u / Esc${C_RST}      Delete word / Clear line / Cancel"
        ""
        "${C_BOLD}${C_BOX}LIMITS & ENGINE COMMANDS${C_RST}"
        "  ${C_CYN}:max-dl <KB|0|inf>${C_RST}   Set download speed limit (aliases: :dl, :limit-dl)"
        "  ${C_CYN}:max-ul <KB|0|inf>${C_RST}   Set upload speed limit (aliases: :ul, :limit-ul)"
        "  ${C_CYN}:max-peers <1..500>${C_RST}  Change max concurrent peers (alias: :peers)"
        "  ${C_CYN}:max-uploads <0..200>${C_RST} Tit-for-Tat upload slots (0 = unlimited)"
        "  ${C_CYN}:threads <1..128>${C_RST}    Change worker thread count (alias: :j)"
        "  ${C_CYN}:seq [on|off]${C_RST}        Toggle or set Sequential download mode"
        "  ${C_CYN}:rarest${C_RST}              Switch to Rarest-First piece selection"
        "  ${C_CYN}:first-last [on|off]${C_RST} Prioritize first & last pieces (video preview)"
        "  ${C_CYN}:pause / :resume${C_RST}     Pause or resume downloading"
        "  ${C_CYN}:seed [on|off]${C_RST}       Keep seeding after 100% completion"
        "  ${C_CYN}:seed-ratio <2.0|0>${C_RST}  Stop seeding at upload ratio limit"
        "  ${C_CYN}:seed-time <60m|0>${C_RST}   Stop seeding after duration (s/m/h/d)"
        "  ${C_CYN}:super-seed [on|off]${C_RST} Toggle BEP 16 Super-Seeding"
        ""
        "${C_BOLD}${C_BOX}NETWORK & PROTOCOL COMMANDS${C_RST}"
        "  ${C_CYN}:announce${C_RST}            Force re-announce to all trackers"
        "  ${C_CYN}:dht [on|off|search]${C_RST} Toggle DHT or trigger immediate DHT peer lookup"
        "  ${C_CYN}:pex [on|off]${C_RST}        Toggle BEP 11 Peer Exchange"
        "  ${C_CYN}:utp [on|off]${C_RST}        Toggle BEP 29 uTP transport"
        "  ${C_CYN}:encrypt <mode>${C_RST}      Set MSE/PE mode: off | allow | prefer | require | rc4"
        ""
        "${C_BOLD}${C_BOX}PEERS, TRACKERS & FILES COMMANDS${C_RST}"
        "  ${C_CYN}:peer <ip:port>${C_RST}      Add peer manually and connect immediately"
        "  ${C_CYN}:ban <ip>${C_RST}            Ban IP and disconnect active worker(s)"
        "  ${C_CYN}:unban <ip|all>${C_RST}      Remove IP from banlist (or clear all)"
        "  ${C_CYN}:kick <ip|slow|all>${C_RST}  Disconnect peer(s) or rotate slow peers"
        "  ${C_CYN}:tracker <url>${C_RST}       Add HTTP/HTTPS/UDP tracker & announce now"
        "  ${C_CYN}:webseed <url>${C_RST}       Add BEP 19 HTTP/HTTPS WebSeed worker"
        "  ${C_CYN}:select <expr>${C_RST}       Select files: all | 0,2,5 | 0-3 | *.mp4"
        "  ${C_CYN}:priority <spec>${C_RST}     File priorities: 0:high,2:low,*.srt:high | reset"
        "  ${C_CYN}:ipfilter <path>${C_RST}     Load ipfilter.dat / P2P blocklist on the fly"
        ""
        "${C_BOLD}${C_BOX}TOOLS & APPEARANCE COMMANDS${C_RST}"
        "  ${C_CYN}:save${C_RST}                Save .resume fast-resume cache immediately"
        "  ${C_CYN}:verify${C_RST}              Re-verify existing pieces in background"
        "  ${C_CYN}:info${C_RST}                Print torrent metadata & hashes to Logs tab"
        "  ${C_CYN}:tab <1|2|3|name>${C_RST}    Switch to peers / files / logs tab"
        "  ${C_CYN}:ascii [on|off]${C_RST}      Switch Unicode / pure ASCII box drawing"
        "  ${C_CYN}:color <256|16|off>${C_RST}  Switch terminal color tier on the fly"
        "  ${C_CYN}:clear${C_RST}               Clear Logs tab buffer"
        "  ${C_CYN}:help [topic]${C_RST}        Open this help (e.g. :help encrypt, :help flags)"
        "  ${C_CYN}:q / :quit${C_RST}           Save state and exit"
        ""
        "${C_BOLD}${C_BOX}MULTI-TORRENT SESSION COMMANDS${C_RST}"
        "  ${C_CYN}:add <path|magnet>${C_RST}   Queue a new .torrent file or magnet:? URI"
        "  ${C_CYN}:rm [job_id]${C_RST}         Stop & remove selected or specified job"
        "  ${C_CYN}:max-active <N>${C_RST}      Change max concurrent active downloads"
        "  ${C_CYN}:inspect [id] / :back${C_RST} Open job detail view / return to list"
        "  ${C_CYN}:watch <dir|off>${C_RST}     Set or disable auto-import watch folder"
        "  ${C_CYN}:save-session [file]${C_RST} Persist multi-torrent session state to file"
        ""
        "${C_BOLD}${C_BOX}PEER FLAGS LEGEND${C_RST}"
        "  ${C_YEL}D / d${C_RST}  Downloading (interested & unchoked) / Interested but choked"
        "  ${C_YEL}U / u${C_RST}  Uploading to peer / Peer interested but choked by us"
        "  ${C_YEL}E / e${C_RST}  MSE/PE encrypted stream (RC4) / MSE/PE header encryption"
        "  ${C_YEL}I${C_RST}      Incoming connection (accepted via --listen)"
        "  ${C_YEL}H / X${C_RST}  BEP 6 Fast Extension / BEP 10 Extension Protocol"
        "  ${C_YEL}P / S${C_RST}  BEP 29 uTP transport / Peer is a Seeder (100%)"
    )

    local total_l=${#hlines[@]} scroll=0
    # Jump to matching topic if :help <topic> was given
    if [[ -n "$topic" ]]; then
        local tl="${topic,,}" idx
        for (( idx = 0; idx < total_l; idx++ )); do
            if [[ "${hlines[idx],,}" == *"$tl"* ]]; then
                scroll=$idx
                break
            fi
        done
    fi

    while true; do
        local rows=24 cols=80
        read -r rows cols < <(stty size </dev/tty 2>/dev/null || echo "24 80")
        (( cols < 64 )) && cols=64
        (( rows < 12 )) && rows=12
        local body_h=$(( rows - 2 ))
        local max_scroll=$(( total_l - body_h ))
        (( max_scroll < 0 )) && max_scroll=0
        (( scroll > max_scroll )) && scroll=$max_scroll
        (( scroll < 0 )) && scroll=0

        TUI_FRAME=""
        local _ln row=1 i
        printf -v _ln '%s  SHaring v%s  %s  %-*s%s' \
            "$C_HDR" "$VERSION" "$G_V" "$(( cols - 22 ))" "HELP  (${scroll}/${max_scroll})" "$C_RST"
        tui_row $(( row++ )) "$_ln"

        for (( i = 0; i < body_h; i++ )); do
            local li=$(( scroll + i ))
            if (( li < total_l )); then
                tui_row $(( row++ )) " ${hlines[li]}"
            else
                tui_row $(( row++ )) ""
            fi
        done

        printf -v _ln '%s %-*s %s' "$C_FTR" "$(( cols - 2 ))" "[j/k/Arrows]Scroll  [PgUp/PgDn]Page  [g/G]Top/Bottom  [q/Esc/Enter]Close Help" "$C_RST"
        tui_row "$rows" "$_ln"
        printf '%s' "$TUI_FRAME" >&"$TUI_FD"

        local k=""
        tui_read_key || break
        k="$REPLY"
        if [[ "$k" == $'\033' ]]; then
            tui_drain_esc
            if [[ "$REPLY" == KEY:* ]]; then
                k="${REPLY#KEY:}"
            else
                case "$REPLY" in
                    ESC)  break ;;
                    UP)   scroll=$(( scroll - 1 )) ;;
                    DOWN) scroll=$(( scroll + 1 )) ;;
                    PGUP) scroll=$(( scroll - body_h + 2 )) ;;
                    PGDN) scroll=$(( scroll + body_h - 2 )) ;;
                esac
                continue
            fi
        fi
        case "$k" in
            q|Q|""|$'\n'|$'\r') break ;;
            j|J) scroll=$(( scroll + 1 )) ;;
            k|K) scroll=$(( scroll - 1 )) ;;
            " ") scroll=$(( scroll + body_h - 2 )) ;;
            b|B) scroll=$(( scroll - body_h + 2 )) ;;
            g)   scroll=0 ;;
            G)   scroll=$max_scroll ;;
        esac
    done
}

# Execute command in Single-Torrent TUI. Returns 1 if :quit requested, 0 otherwise.
TUI_SINGLE_CMDS="help tab ascii color clear max-dl max-ul max-peers max-uploads threads seq rarest first-last priority pause resume seed seed-ratio seed-time super-seed announce dht pex utp encrypt peer ban unban kick tracker webseed select ipfilter save verify info quit"
tui_exec_cmd() {
    local raw="$1"
    # Trim leading/trailing whitespace
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    [[ -z "$raw" ]] && return 0

    local cmd arg1 rest
    read -r cmd arg1 rest <<< "$raw"
    local full_arg="${raw#"$cmd"}"
    full_arg="${full_arg#"${full_arg%%[![:space:]]*}"}"
    cmd="${cmd,,}"

    case "$cmd" in
        q|quit|exit)
            tui_cmd_set_msg "Quitting..."
            return 1 ;;
        h|help|\?)
            tui_show_help "$arg1" ;;
        tab)
            case "${arg1,,}" in
                1|p|peers) TUI_TAB=1; tui_cmd_set_msg "Tab: Peers" ;;
                2|f|files) TUI_TAB=2; tui_cmd_set_msg "Tab: Files" ;;
                3|l|logs)  TUI_TAB=3; tui_cmd_set_msg "Tab: Logs" ;;
                *) tui_cmd_set_msg "Usage: :tab <1|2|3|peers|files|logs>" ;;
            esac ;;
        ascii)
            case "${arg1,,}" in
                on|1|true)   TUI_FORCE_ASCII=1 ;;
                off|0|false) TUI_FORCE_ASCII=0 ;;
                ""|toggle)   TUI_FORCE_ASCII=$(( 1 - T_ASCII )) ;;
                *) tui_cmd_set_msg "Usage: :ascii [on|off|toggle]"; return 0 ;;
            esac
            tui_init_theme
            tui_cmd_set_msg "Glyphs: $( (( T_ASCII )) && echo ASCII || echo Unicode )" ;;
        color|colour)
            case "${arg1,,}" in
                off|0|none|mono) TUI_NO_COLOR=1; tui_init_theme ;;
                16)  TUI_NO_COLOR=0; NO_COLOR="" COLORTERM="" TERM=xterm tui_init_theme ;;
                256|on) TUI_NO_COLOR=0; NO_COLOR="" COLORTERM=truecolor TERM=xterm-256color tui_init_theme ;;
                *) tui_cmd_set_msg "Usage: :color <256|16|off>"; return 0 ;;
            esac
            tui_cmd_set_msg "Color tier: ${T_COLOR}" ;;
        clear)
            : > "$WORKDIR/tui.log"
            tui_cmd_set_msg "Logs cleared" ;;
        max-dl|dl|limit-dl)
            if [[ "$arg1" == "inf" || "$arg1" == "none" || "$arg1" == "0" ]]; then
                MAX_DL_KBS=0
            elif [[ "$arg1" =~ ^[0-9]+$ ]]; then
                MAX_DL_KBS="$arg1"
            else
                tui_cmd_set_msg "Usage: :max-dl <KiB/s|0|inf>"; return 0
            fi
            printf '%d\n' "$MAX_DL_KBS" > "$WORKDIR/max_dl"
            local lbl; lbl=$( (( MAX_DL_KBS > 0 )) && echo "${MAX_DL_KBS} KiB/s" || echo "unlimited" )
            log_info "Download limit set to $lbl"
            tui_cmd_set_msg "DL limit: $lbl" ;;
        max-ul|ul|limit-ul)
            if [[ "$arg1" == "inf" || "$arg1" == "none" || "$arg1" == "0" ]]; then
                MAX_UL_KBS=0
            elif [[ "$arg1" =~ ^[0-9]+$ ]]; then
                MAX_UL_KBS="$arg1"
            else
                tui_cmd_set_msg "Usage: :max-ul <KiB/s|0|inf>"; return 0
            fi
            printf '%d\n' "$MAX_UL_KBS" > "$WORKDIR/max_ul"
            local lbl; lbl=$( (( MAX_UL_KBS > 0 )) && echo "${MAX_UL_KBS} KiB/s" || echo "unlimited" )
            log_info "Upload limit set to $lbl"
            tui_cmd_set_msg "UL limit: $lbl" ;;
        max-peers|peers)
            if [[ "$arg1" =~ ^[0-9]+$ ]] && (( arg1 >= 1 && arg1 <= 500 )); then
                MAX_PEERS="$arg1"
                log_info "MAX_PEERS set to $MAX_PEERS"
                tui_cmd_set_msg "Max peers: $MAX_PEERS"
            else
                tui_cmd_set_msg "Usage: :max-peers <1..500>"
            fi ;;
        threads|j)
            if [[ "$arg1" =~ ^[0-9]+$ ]] && (( arg1 >= 1 && arg1 <= 128 )); then
                THREADS="$arg1"
                log_info "THREADS set to $THREADS"
                tui_cmd_set_msg "Threads: $THREADS"
            else
                tui_cmd_set_msg "Usage: :threads <1..128>"
            fi ;;
        seq|sequential)
            case "${arg1,,}" in
                on|1|true)   SEQUENTIAL=1 ;;
                off|0|false) SEQUENTIAL=0 ;;
                "")          SEQUENTIAL=$(( 1 - SEQUENTIAL )) ;;
                *) tui_cmd_set_msg "Usage: :seq [on|off]"; return 0 ;;
            esac
            printf '%d\n' "$SEQUENTIAL" > "$WORKDIR/sequential"
            local mode_s; mode_s=$( (( SEQUENTIAL )) && echo "Sequential" || echo "Rarest-First" )
            log_info "Piece selection: $mode_s"
            tui_cmd_set_msg "Mode: $mode_s" ;;
        rarest)
            SEQUENTIAL=0
            printf '0\n' > "$WORKDIR/sequential"
            log_info "Piece selection: Rarest-First"
            tui_cmd_set_msg "Mode: Rarest-First" ;;
        pause)
            TUI_PAUSED=1; : > "$WORKDIR/paused"
            log_warn "Paused downloads"
            tui_cmd_set_msg "Paused" ;;
        resume|unpause)
            TUI_PAUSED=0; rm -f "$WORKDIR/paused"
            log_info "Resumed downloads"
            tui_cmd_set_msg "Resumed" ;;
        seed)
            case "${arg1,,}" in
                on|1|true)   SEED_AFTER=1 ;;
                off|0|false) SEED_AFTER=0 ;;
                "")          SEED_AFTER=$(( 1 - SEED_AFTER )) ;;
                *) tui_cmd_set_msg "Usage: :seed [on|off]"; return 0 ;;
            esac
            printf '%d\n' "$SEED_AFTER" > "$WORKDIR/seed_mode"
            log_info "Seed after download: $( (( SEED_AFTER )) && echo ON || echo OFF )"
            tui_cmd_set_msg "Seed after DL: $( (( SEED_AFTER )) && echo ON || echo OFF )" ;;
        super-seed)
            case "${arg1,,}" in
                on|1|true)   SUPER_SEED=1; SEED_AFTER=1 ;;
                off|0|false) SUPER_SEED=0 ;;
                "")          SUPER_SEED=$(( 1 - SUPER_SEED )); (( SUPER_SEED )) && SEED_AFTER=1 ;;
                *) tui_cmd_set_msg "Usage: :super-seed [on|off]"; return 0 ;;
            esac
            log_info "Super-seeding: $( (( SUPER_SEED )) && echo ON || echo OFF )"
            tui_cmd_set_msg "Super-seed: $( (( SUPER_SEED )) && echo ON || echo OFF )" ;;
        announce|reannounce)
            log_info "Manual re-announce triggered..."
            announce_all_trackers "" 0 0 0 &
            tui_cmd_set_msg "Re-announcing to ${#TRACKERS[@]} tracker(s)..." ;;
        dht)
            case "${arg1,,}" in
                on|1)  ENABLE_DHT=1; log_info "DHT enabled"; tui_cmd_set_msg "DHT: ON" ;;
                off|0) ENABLE_DHT=0; log_info "DHT disabled"; tui_cmd_set_msg "DHT: OFF" ;;
                ""|search|find)
                    if (( TORRENT_PRIVATE )); then
                        tui_cmd_set_msg "Private torrent: DHT disabled by spec"
                    else
                        ENABLE_DHT=1
                        dht_discover_peers &
                        log_info "Manual DHT peer search started..."
                        tui_cmd_set_msg "DHT search started..."
                    fi ;;
                *) tui_cmd_set_msg "Usage: :dht [on|off|search]" ;;
            esac ;;
        pex)
            case "${arg1,,}" in
                on|1)  ENABLE_PEX=1 ;;
                off|0) ENABLE_PEX=0 ;;
                "")    ENABLE_PEX=$(( 1 - ENABLE_PEX )) ;;
                *) tui_cmd_set_msg "Usage: :pex [on|off]"; return 0 ;;
            esac
            log_info "PEX: $( (( ENABLE_PEX )) && echo ON || echo OFF )"
            tui_cmd_set_msg "PEX: $( (( ENABLE_PEX )) && echo ON || echo OFF )" ;;
        utp)
            case "${arg1,,}" in
                on|1)  ENABLE_UTP=1 ;;
                off|0) ENABLE_UTP=0 ;;
                "")    ENABLE_UTP=$(( 1 - ENABLE_UTP )) ;;
                *) tui_cmd_set_msg "Usage: :utp [on|off]"; return 0 ;;
            esac
            log_info "uTP: $( (( ENABLE_UTP )) && echo ON || echo OFF )"
            tui_cmd_set_msg "uTP: $( (( ENABLE_UTP )) && echo ON || echo OFF )" ;;
        encrypt|enc)
            case "${arg1,,}" in
                off|allow|prefer|require|rc4)
                    ENCRYPT_MODE="${arg1,,}"
                    log_info "Encryption mode set to $ENCRYPT_MODE (applies to new connections)"
                    tui_cmd_set_msg "Encryption: $ENCRYPT_MODE" ;;
                *) tui_cmd_set_msg "Usage: :encrypt <off|allow|prefer|require|rc4>" ;;
            esac ;;
        peer|add-peer)
            if [[ "$arg1" =~ ^(\[[0-9a-fA-F:]+\]|[^:]+):[0-9]+$ ]]; then
                printf '%s\n' "$arg1" >> "$WORKDIR/peers/known"
                local p_tag
                if [[ "$arg1" == \[*\]* ]]; then
                    local _pip="${arg1#\[}"; _pip="${_pip%%\]*}"
                    p_tag="${_pip//:/_}_${arg1##*\]:}"
                else
                    p_tag="${arg1%:*}_${arg1##*:}"
                fi
                rm -f "$WORKDIR/peers/cooldown/$p_tag"
                peer_worker "$arg1" 0 0 &
                log_info "Added & connecting to manual peer $arg1"
                tui_cmd_set_msg "Connecting to $arg1..."
            else
                tui_cmd_set_msg "Usage: :peer <ip:port>"
            fi ;;
        ban)
            if [[ -n "$arg1" ]]; then
                local bip="${arg1%:*}"
                printf '%s\n' "$bip" >> "$WORKDIR/peers/banned"
                local af pt ppid
                for af in "$WORKDIR/peers/active/${bip}_"*; do
                    [[ -f "$af" ]] || continue
                    read -r ppid _ < "$af" 2>/dev/null || ppid=""
                    [[ -n "$ppid" ]] && kill_tree "$ppid" KILL 2>/dev/null || true
                    rm -f "$af" "$WORKDIR/peers/info/${af##*/}"
                done
                log_warn "Banned IP $bip"
                tui_cmd_set_msg "Banned $bip"
            else
                tui_cmd_set_msg "Usage: :ban <ip>"
            fi ;;
        unban)
            if [[ "$arg1" == "all" ]]; then
                : > "$WORKDIR/peers/banned"
                log_info "Cleared banned IP list"
                tui_cmd_set_msg "Unbanned all IPs"
            elif [[ -n "$arg1" ]]; then
                local tmpb="$WORKDIR/peers/banned.tmp" line
                : > "$tmpb"
                while IFS= read -r line; do
                    [[ "$line" != "$arg1" ]] && printf '%s\n' "$line" >> "$tmpb"
                done < "$WORKDIR/peers/banned"
                mv -f "$tmpb" "$WORKDIR/peers/banned"
                log_info "Unbanned IP $arg1"
                tui_cmd_set_msg "Unbanned $arg1"
            else
                tui_cmd_set_msg "Usage: :unban <ip|all>"
            fi ;;
        kick)
            if [[ "$arg1" == "all" ]]; then
                local af ppid cnt=0
                for af in "$WORKDIR"/peers/active/*; do
                    [[ -f "$af" ]] || continue
                    read -r ppid _ < "$af" 2>/dev/null || ppid=""
                    [[ -n "$ppid" ]] && kill_tree "$ppid" KILL 2>/dev/null || true
                    rm -f "$af" "$WORKDIR/peers/info/${af##*/}"
                    cnt=$(( cnt + 1 ))
                done
                log_warn "Kicked all $cnt active peer(s)"
                tui_cmd_set_msg "Kicked $cnt peer(s)"
            elif [[ "$arg1" == "slow" ]]; then
                rotate_slow_peers "$MAX_PEERS" 1
                tui_cmd_set_msg "Rotated slow peers"
            elif [[ -n "$arg1" ]]; then
                local ktag="${arg1//:/_}" af ppid cnt=0
                for af in "$WORKDIR/peers/active/${ktag}"*; do
                    [[ -f "$af" ]] || continue
                    read -r ppid _ < "$af" 2>/dev/null || ppid=""
                    [[ -n "$ppid" ]] && kill_tree "$ppid" KILL 2>/dev/null || true
                    rm -f "$af" "$WORKDIR/peers/info/${af##*/}"
                    cnt=$(( cnt + 1 ))
                done
                tui_cmd_set_msg "Kicked $cnt matching peer(s)"
            else
                tui_cmd_set_msg "Usage: :kick <ip[:port]|slow|all>"
            fi ;;
        tracker|add-tracker)
            if [[ "$arg1" == http://* || "$arg1" == https://* || "$arg1" == udp://* ]]; then
                TRACKERS+=("$arg1")
                log_info "Added tracker $arg1, announcing..."
                if [[ "$arg1" == udp://* ]]; then tracker_announce_udp "$arg1" "" 0 0 0 &
                else tracker_announce_http "$arg1" "" 0 0 0 &
                fi
                tui_cmd_set_msg "Added tracker: ${arg1:0:40}"
            else
                tui_cmd_set_msg "Usage: :tracker <http://...|https://...|udp://...>"
            fi ;;
        webseed|add-webseed)
            if [[ "$arg1" == http://* || "$arg1" == https://* ]]; then
                WEBSEEDS+=("$arg1")
                webseed_worker "$arg1" &
                log_info "Started WebSeed worker for $arg1"
                tui_cmd_set_msg "Added WebSeed: ${arg1:0:40}"
            else
                tui_cmd_set_msg "Usage: :webseed <http://...|https://...>"
            fi ;;
        select)
            if [[ -z "$full_arg" ]]; then
                tui_cmd_set_msg "Usage: :select <all|0,2,5|0-3|*.mp4>"
            else
                if [[ "$full_arg" == "all" || "$full_arg" == "*" ]]; then
                    SELECT_FILTER=""
                else
                    SELECT_FILTER="$full_arg"
                fi
                apply_file_selection
                storage_init 2>/dev/null || true
                log_info "File selection updated: ${SELECT_FILTER:-all} ($WANTED_PIECES/$NUM_PIECES wanted pieces)"
                tui_cmd_set_msg "Selected: ${SELECT_FILTER:-all} ($WANTED_PIECES pcs)"
            fi ;;
        priority|prio)
            if [[ -z "$full_arg" ]]; then
                tui_cmd_set_msg "Usage: :priority <0:high,2:low,*.srt:high|reset>"
            else
                [[ "$full_arg" == "reset" || "$full_arg" == "clear" ]] && PRIORITY_SPEC="" || PRIORITY_SPEC="$full_arg"
                apply_file_selection
                storage_init 2>/dev/null || true
                log_info "File priorities updated: ${PRIORITY_SPEC:-default}"
                tui_cmd_set_msg "Priorities: ${PRIORITY_SPEC:-default}"
            fi ;;
        first-last|fl)
            case "${arg1,,}" in
                on|1|true)   FIRST_LAST=1 ;;
                off|0|false) FIRST_LAST=0 ;;
                "")          FIRST_LAST=$(( 1 - FIRST_LAST )) ;;
                *) tui_cmd_set_msg "Usage: :first-last [on|off]"; return 0 ;;
            esac
            apply_file_selection
            log_info "First & Last piece priority: $( (( FIRST_LAST )) && echo ON || echo OFF )"
            tui_cmd_set_msg "First/Last priority: $( (( FIRST_LAST )) && echo ON || echo OFF )" ;;
        seed-ratio|ratio)
            local rm_val
            if rm_val=$(parse_ratio_mille "$arg1"); then
                SEED_RATIO_MILLE="$rm_val"
                local rlbl=$( (( rm_val > 0 )) && printf '%d.%02d' "$(( rm_val / 1000 ))" "$(( (rm_val % 1000) / 10 ))" || echo "unlimited" )
                log_info "Seed ratio limit: $rlbl"
                tui_cmd_set_msg "Seed ratio: $rlbl"
            else
                tui_cmd_set_msg "Usage: :seed-ratio <2.0|0|off>"
            fi ;;
        seed-time)
            local st_val
            if st_val=$(parse_duration_sec "$arg1"); then
                SEED_TIME_SEC="$st_val"
                local slbl=$( (( st_val > 0 )) && echo "${st_val}s" || echo "unlimited" )
                log_info "Seed time limit: $slbl"
                tui_cmd_set_msg "Seed time: $slbl"
            else
                tui_cmd_set_msg "Usage: :seed-time <60m|2h|0|off>"
            fi ;;
        max-uploads|uploads)
            if [[ "$arg1" =~ ^[0-9]+$ ]] && (( arg1 >= 0 && arg1 <= 200 )); then
                MAX_UPLOADS="$arg1"
                printf '%d\n' "$MAX_UPLOADS" > "$WORKDIR/max_uploads"
                log_info "Tit-for-Tat upload slots: $( (( MAX_UPLOADS > 0 )) && echo "$MAX_UPLOADS" || echo unlimited )"
                tui_cmd_set_msg "Upload slots: $( (( MAX_UPLOADS > 0 )) && echo "$MAX_UPLOADS" || echo unlimited )"
            else
                tui_cmd_set_msg "Usage: :max-uploads <0..200>"
            fi ;;
        ipfilter)
            if [[ -f "$full_arg" ]]; then
                IPFILTER_FILE="$full_arg"
                IPFILTER_STARTS=(); IPFILTER_ENDS=()
                load_ipfilter
                tui_cmd_set_msg "Loaded IPFilter (${#IPFILTER_STARTS[@]} rules)"
            else
                tui_cmd_set_msg "File not found: $full_arg"
            fi ;;
        save|resume-save)
            resume_save
            log_ok "Saved fast-resume state"
            tui_cmd_set_msg "Fast-resume saved" ;;
        verify|recheck)
            log_info "Re-verifying existing pieces from disk..."
            verify_existing_pieces 1 &
            tui_cmd_set_msg "Piece verification started in background" ;;
        info)
            TUI_TAB=3
            log_info "Torrent: $TORRENT_NAME | v$TORRENT_VERSION | $(format_bytes "${REAL_TOTAL_LENGTH:-$TOTAL_LENGTH}") | $NUM_PIECES pcs x $(format_bytes "$PIECE_LENGTH")"
            [[ -n "$INFO_HASH_V1" ]] && log_info "Hash v1: $INFO_HASH_V1"
            [[ -n "$INFO_HASH_V2" ]] && log_info "Hash v2: $INFO_HASH_V2"
            log_info "Trackers: ${#TRACKERS[@]} | WebSeeds: ${#WEBSEEDS[@]} | Files: $NUM_FILES | Out: $OUT_DIR"
            tui_cmd_set_msg "Torrent info written to Logs tab" ;;
        *)
            tui_cmd_set_msg "Unknown command: :$cmd (try :help)" ;;
    esac
    return 0
}

# Non-blocking 4 FPS key poll (-t 0.25) -> returns 1 if user pressed 'q' or ran :quit
tui_poll_key() {
    local key=""
    if tui_read_key 0.25; then
        key="$REPLY"
        # Fully drain any ESC/CSI/mouse/Kitty-u sequence (wheel, arrows, Emacs M-x, any layout)
        if [[ "$key" == $'\033' ]]; then
            tui_drain_esc
            if [[ "$REPLY" == KEY:* ]]; then
                key="${REPLY#KEY:}"
            else
                case "$REPLY" in
                    ALT_X)
                        if tui_read_cmd "M-x " "$TUI_SINGLE_CMDS"; then
                            tui_exec_cmd "$REPLY" || return 1
                        fi ;;
                    UP)   (( TUI_TAB == 2 && TUI_FILE_SCROLL > 0 )) && TUI_FILE_SCROLL=$(( TUI_FILE_SCROLL - 1 )) ;;
                    DOWN) (( TUI_TAB == 2 && TUI_FILE_SCROLL + 1 < NUM_FILES )) && TUI_FILE_SCROLL=$(( TUI_FILE_SCROLL + 1 )) ;;
                    PGUP) (( TUI_TAB == 2 )) && { TUI_FILE_SCROLL=$(( TUI_FILE_SCROLL - 10 )); (( TUI_FILE_SCROLL < 0 )) && TUI_FILE_SCROLL=0; } ;;
                    PGDN) (( TUI_TAB == 2 )) && { TUI_FILE_SCROLL=$(( TUI_FILE_SCROLL + 10 )); (( TUI_FILE_SCROLL >= NUM_FILES )) && TUI_FILE_SCROLL=$(( NUM_FILES > 0 ? NUM_FILES - 1 : 0 )); } ;;
                esac
                return 0
            fi
        fi
        case "$key" in
            j|J) (( TUI_TAB == 2 && TUI_FILE_SCROLL + 1 < NUM_FILES )) && TUI_FILE_SCROLL=$(( TUI_FILE_SCROLL + 1 )) ;;
            k|K) (( TUI_TAB == 2 && TUI_FILE_SCROLL > 0 )) && TUI_FILE_SCROLL=$(( TUI_FILE_SCROLL - 1 )) ;;
            ":")
                if tui_read_cmd ":" "$TUI_SINGLE_CMDS"; then
                    tui_exec_cmd "$REPLY" || return 1
                fi ;;
            "?") tui_show_help ;;
            q|Q) return 1 ;;
            p|P|" ")
                if (( TUI_PAUSED )); then
                    TUI_PAUSED=0
                    rm -f "$WORKDIR/paused"
                    log_info "Resumed downloads"
                else
                    TUI_PAUSED=1
                    : > "$WORKDIR/paused"
                    log_warn "Paused downloads"
                fi ;;
            1) TUI_TAB=1 ;;
            2) TUI_TAB=2 ;;
            3) TUI_TAB=3 ;;
            $'\t') TUI_TAB=$(( (TUI_TAB % 3) + 1 )) ;;
            s|S)
                SEQUENTIAL=$(( 1 - SEQUENTIAL ))
                printf '%d\n' "$SEQUENTIAL" > "$WORKDIR/sequential"
                log_info "Piece selection: $( (( SEQUENTIAL )) && echo Sequential || echo Rarest-First )" ;;
            +|"=")
                MAX_DL_KBS=$(( MAX_DL_KBS + 100 ))
                printf '%d\n' "$MAX_DL_KBS" > "$WORKDIR/max_dl"
                log_info "Download limit: ${MAX_DL_KBS} KiB/s" ;;
            -|_)
                MAX_DL_KBS=$(( MAX_DL_KBS >= 100 ? MAX_DL_KBS - 100 : 0 ))
                printf '%d\n' "$MAX_DL_KBS" > "$WORKDIR/max_dl"
                log_info "Download limit: $( (( MAX_DL_KBS > 0 )) && echo "${MAX_DL_KBS} KiB/s" || echo unlimited )" ;;
            a|A)
                log_info "Manual re-announce triggered..."
                announce_all_trackers "" 0 0 0 & ;;
        esac
    fi
    return 0
}

run_download() {
    generate_peer_id
    if [[ -n "$JOB_DIR" ]]; then
        WORKDIR="$JOB_DIR"
        TUI_ACTIVE=1 # route logs to $WORKDIR/tui.log cleanly
    else
        local base_tmp="${TMPDIR:-/tmp}"
        [[ -d /dev/shm && -w /dev/shm ]] && base_tmp="/dev/shm"
        WORKDIR=$(mktemp -d "${base_tmp}/sharing.XXXXXX")
    fi
    mkdir -p "$WORKDIR/pieces/have" "$WORKDIR/pieces/lock" "$WORKDIR/pieces/wip" "$WORKDIR/pieces/solo" \
        "$WORKDIR/peers/active" "$WORKDIR/peers/avail" "$WORKDIR/peers/info" "$WORKDIR/peers/cooldown" \
        "$WORKDIR/peers/strikes" "$WORKDIR/peers/unchoke" "$WORKDIR/peers/suspects" "$WORKDIR/v2_layers" "$WORKDIR/stats"
    printf '%d\n' "$MAX_UPLOADS" > "$WORKDIR/max_uploads"
    : > "$WORKDIR/peers/known"
    : > "$WORKDIR/peers/banned"
    load_ipfilter

    cleanup_main() {
        local sig="${1:-EXIT}"
        [[ -z "$JOB_DIR" ]] && tui_leave
        [[ -n "$WORKDIR" && -d "$WORKDIR" ]] || return 0
        : > "$WORKDIR/stop"
        local p
        for p in $(jobs -p 2>/dev/null); do kill_tree "$p" KILL; done
        wait 2>/dev/null || true
        if [[ "$sig" != "DONE" && -n "$INFO_HASH_HEX" ]]; then
            resume_save
            local dl ul have_cnt left
            dl=$(sum_stat_files "$WORKDIR/stats/dl_*")
            ul=$(sum_stat_files "$WORKDIR/stats/ul_*")
            have_cnt=$(ls -1 "$WORKDIR/pieces/have" 2>/dev/null | wc -l)
            left=$(( TOTAL_LENGTH - have_cnt * PIECE_LENGTH ))
            (( left < 0 )) && left=0
            announce_all_trackers "stopped" "$dl" "$ul" "$left" >/dev/null 2>&1 || true
        fi
        # Preserve JOB_DIR for parent session manager; only rm temp WORKDIR in single mode
        [[ -z "$JOB_DIR" ]] && rm -rf "$WORKDIR" 2>/dev/null || true
    }
    trap '[[ -z "$JOB_DIR" ]] && printf "\n" >&2; log_warn "Interrupted, stopping..."; cleanup_main INT; exit 130' INT TERM

    # Handle magnet:? URI via BEP 9/10 metadata resolution
    if [[ "$TORRENT_INPUT" == magnet:* ]]; then
        parse_magnet_uri "$TORRENT_INPUT" || { cleanup_main ERR; return 1; }
        [[ -n "$JOB_DIR" ]] && printf 'META|%s|%s|0.0|0|0|0|0|0|0|0|-1|0|%s\n' "$TORRENT_NAME" "$TORRENT_VERSION" "$INFO_HASH_HEX" > "$JOB_DIR/status"
        resolve_magnet_metadata || { log_err "Failed to resolve magnet metadata"; cleanup_main ERR; return 1; }
        TORRENT_FILE="$WORKDIR/magnet.torrent"
    else
        TORRENT_FILE="$TORRENT_INPUT"
    fi

    local FINAL_OUT_DIR="$OUT_DIR"
    local using_temp_dir=0
    if [[ -n "$TEMP_DIR" && "$TEMP_DIR" != "$OUT_DIR" ]]; then
        # Download into TEMP_DIR first, then move to FINAL_OUT_DIR at 100%
        OUT_DIR="$TEMP_DIR"
        using_temp_dir=1
    fi

    load_torrent "$TORRENT_FILE" || { cleanup_main ERR; return 1; }
    if [[ -n "$JOB_DIR" ]]; then
        printf '%s\n' "$INFO_HASH_HEX" > "$JOB_DIR/info_hash"
        printf '%s\n' "$TORRENT_FILE" > "$JOB_DIR/torrent_file"
        printf '%s\n' "$TORRENT_NAME" > "$JOB_DIR/name"
    fi

    log_info "Torrent:  $TORRENT_NAME (BitTorrent v$TORRENT_VERSION)"
    [[ -n "$INFO_HASH_V1" ]] && log_info "Hash v1:  $INFO_HASH_V1"
    [[ -n "$INFO_HASH_V2" ]] && log_info "Hash v2:  $INFO_HASH_V2"
    log_info "Size:     $(format_bytes "${REAL_TOTAL_LENGTH:-$TOTAL_LENGTH}") ($WANTED_PIECES/$NUM_PIECES wanted pcs x $(format_bytes "$PIECE_LENGTH"), ${REAL_NUM_FILES:-$NUM_FILES} file(s))"
    log_info "Engine:   $THREADS threads | max $MAX_PEERS peers | enc:$ENCRYPT_MODE | DHT:$ENABLE_DHT PEX:$ENABLE_PEX LSD:$ENABLE_LSD | WebSeeds:${#WEBSEEDS[@]} | socat:$HAS_SOCAT openssl:$HAS_OPENSSL"

    if [[ -n "$JOB_DIR" ]]; then
        # Managed job mode: do not open per-job listener (session manager runs shared mux)
        :
    else
        # Start optional incoming listener, DHT responder, LSD, UPnP / NAT-PMP
        start_incoming_listener
        start_dht_responder
        lsd_start
        upnp_map_port 2>/dev/null &
        natpmp_map_port 2>/dev/null &
    fi

    check_disk_space || { cleanup_main ERR; return 1; }
    storage_init || { log_err "Failed to initialize output files"; cleanup_main ERR; return 1; }
    verify_existing_pieces

    local have_cnt
    have_cnt=$(ls -1 "$WORKDIR/pieces/have" 2>/dev/null | wc -l)
    if (( have_cnt >= WANTED_PIECES && ! SEED_AFTER )); then
        if [[ -n "$JOB_DIR" ]]; then
            printf 'DONE|%s|%s|100.0|%d|%d|0|0|0|0|0|0|%d|%s\n' \
                "$TORRENT_NAME" "$TORRENT_VERSION" "$have_cnt" "$WANTED_PIECES" "$TOTAL_LENGTH" "$INFO_HASH_HEX" > "$JOB_DIR/status"
        fi
        log_ok "Already 100% complete! (--no-seed set, exiting)"
        cleanup_main DONE
        return 0
    fi

    # Precompute session DH keypair once if MSE/PE is actively preferred/required
    if [[ "$ENCRYPT_MODE" == "prefer" || "$ENCRYPT_MODE" == "require" || "$ENCRYPT_MODE" == "rc4" ]]; then
        dh_ensure_session_keypair
    fi

    local mp
    for mp in "${MANUAL_PEERS[@]}"; do printf '%s\n' "$mp" >> "$WORKDIR/peers/known"; done

    local init_left=$(( TOTAL_LENGTH - have_cnt * PIECE_LENGTH ))
    (( init_left < 0 )) && init_left=0
    announce_all_trackers "started" 0 0 "$init_left"

    # Spawn BEP 19 HTTP & HTTPS WebSeed workers
    local ws
    for ws in "${WEBSEEDS[@]}"; do
        [[ "$ws" == http://* || "$ws" == https://* ]] && webseed_worker "$ws" 2>/dev/null &
    done

    local last_announce last_rotate last_unchoke last_dl=0 last_ul=0 last_ts completed_announced=0 dl_spd=0 ul_spd=0 seed_start_ts=0
    last_announce=${EPOCHSECONDS:-$(date +%s)}
    last_rotate=$last_announce
    last_unchoke=$last_announce
    last_ts=$last_announce
    if (( have_cnt >= WANTED_PIECES )); then
        completed_announced=1
        seed_start_ts=$last_announce
    fi

    [[ -z "$JOB_DIR" ]] && tui_enter

    while [[ ! -f "$WORKDIR/stop" ]]; do
        reclaim_stale_locks

        have_cnt=$(ls -1 "$WORKDIR/pieces/have" 2>/dev/null | wc -l)
        local active_cnt
        active_cnt=$(ls -1 "$WORKDIR/peers/active" 2>/dev/null | wc -l)

        local now=${EPOCHSECONDS:-$(date +%s)}
        local cur_dl cur_ul
        cur_dl=$(sum_stat_files "$WORKDIR/stats/dl_*")
        cur_ul=$(sum_stat_files "$WORKDIR/stats/ul_*")
        # Compute exact total speed: sum of live per-peer speeds (matches peer table 1:1!)
        # Fallback to delta of stats/dl_* & stats/ul_* if webseeds are active
        local cur_ms sum_pbps=0 sum_ubps=0 pf_i _p1 _p2 _p3 _p4 _p5 _p6 _pbps _p8 _p9 _pubps
        for pf_i in "$WORKDIR"/peers/info/*; do
            [[ -f "$pf_i" ]] || continue
            _pbps=0; _pubps=0
            IFS='|' read -r _p1 _p2 _p3 _p4 _p5 _p6 _pbps _p8 _p9 _pubps < "$pf_i" 2>/dev/null || continue
            sum_pbps=$(( sum_pbps + ${_pbps:-0} ))
            sum_ubps=$(( sum_ubps + ${_pubps:-0} ))
        done
        local dt=$(( now - last_ts ))
        if (( dt >= 1 )); then
            local raw_dl_spd=$(( (cur_dl - last_dl) / dt ))
            (( raw_dl_spd < 0 )) && raw_dl_spd=0
            local raw_ul_spd=$(( (cur_ul - last_ul) / dt ))
            (( raw_ul_spd < 0 )) && raw_ul_spd=0
            if (( sum_pbps > 0 && ${#WEBSEEDS[@]} == 0 )); then
                dl_spd=$sum_pbps
            else
                dl_spd=$raw_dl_spd
            fi
            if (( sum_ubps > 0 )); then ul_spd=$sum_ubps
            else ul_spd=$raw_ul_spd; fi
            last_dl=$cur_dl; last_ul=$cur_ul; last_ts=$now
        else
            (( sum_pbps > 0 && ${#WEBSEEDS[@]} == 0 )) && dl_spd=$sum_pbps
            (( sum_ubps > 0 )) && ul_spd=$sum_ubps
        fi

        if [[ -n "$JOB_DIR" ]]; then
            local jstate="DL"
            if [[ -f "$WORKDIR/paused" ]]; then jstate="PAUSED"
            elif (( have_cnt >= WANTED_PIECES )); then jstate="SEED"
            fi
            local pct10=$(( WANTED_PIECES > 0 ? have_cnt * 1000 / WANTED_PIECES : 1000 ))
            local rem_b=$(( TOTAL_LENGTH - have_cnt * PIECE_LENGTH ))
            (( rem_b < 0 )) && rem_b=0
            local eta_s=-1; (( dl_spd > 0 )) && eta_s=$(( rem_b / dl_spd ))
            printf '%s|%s|%s|%d.%d|%d|%d|%d|%d|%d|%d|%d|%d|%d|%s\n' \
                "$jstate" "$TORRENT_NAME" "$TORRENT_VERSION" "$(( pct10 / 10 ))" "$(( pct10 % 10 ))" \
                "$have_cnt" "$WANTED_PIECES" "$dl_spd" "$ul_spd" "$cur_dl" "$cur_ul" \
                "$active_cnt" "$eta_s" "$TOTAL_LENGTH" "$INFO_HASH_HEX" > "$JOB_DIR/status.tmp" \
                && mv -f "$JOB_DIR/status.tmp" "$JOB_DIR/status" 2>/dev/null || true
        elif (( TUI_ACTIVE )); then
            tui_draw "$have_cnt" "$WANTED_PIECES" "$dl_spd" "$ul_spd" "$active_cnt" "$cur_dl" "$cur_ul"
        else
            draw_progress "$have_cnt" "$WANTED_PIECES" "$dl_spd" "$ul_spd" "$active_cnt"
        fi

        if (( have_cnt >= WANTED_PIECES )); then
            if (( ! completed_announced )); then
                (( ! QUIET && ! TUI_ACTIVE )) && printf '\n' >&2
                if (( using_temp_dir )); then
                    move_temp_to_final "$TEMP_DIR" "$FINAL_OUT_DIR"
                    using_temp_dir=0
                fi
                resume_save
                log_ok "Download complete! All $WANTED_PIECES wanted pieces verified (v$TORRENT_VERSION OK)."
                announce_all_trackers "completed" "$cur_dl" "$cur_ul" 0
                run_on_complete_hook
                completed_announced=1
                seed_start_ts=$now
            fi
            # Check --seed-ratio and --seed-time limits
            local seed_limit_hit=0
            local ratio_base=$(( REAL_TOTAL_LENGTH > 0 ? REAL_TOTAL_LENGTH : TOTAL_LENGTH ))
            if (( SEED_RATIO_MILLE > 0 && ratio_base > 0 )); then
                local cur_ratio_mille=$(( cur_ul * 1000 / ratio_base ))
                if (( cur_ratio_mille >= SEED_RATIO_MILLE )); then
                    log_ok "Seed ratio limit reached ($(printf '%d.%02d' "$(( cur_ratio_mille / 1000 ))" "$(( (cur_ratio_mille % 1000) / 10 ))")), stopping."
                    seed_limit_hit=1
                fi
            fi
            if (( ! seed_limit_hit && SEED_TIME_SEC > 0 && seed_start_ts > 0 && now - seed_start_ts >= SEED_TIME_SEC )); then
                log_ok "Seed time limit reached (${SEED_TIME_SEC}s), stopping."
                seed_limit_hit=1
            fi
            if (( ! SEED_AFTER || seed_limit_hit )); then
                if [[ -n "$JOB_DIR" ]]; then
                    printf 'DONE|%s|%s|100.0|%d|%d|0|0|%d|%d|0|0|%d|%s\n' \
                        "$TORRENT_NAME" "$TORRENT_VERSION" "$have_cnt" "$WANTED_PIECES" \
                        "$cur_dl" "$cur_ul" "$TOTAL_LENGTH" "$INFO_HASH_HEX" > "$JOB_DIR/status"
                fi
                break
            fi
        fi

        local is_paused=0
        [[ -f "$WORKDIR/paused" ]] && is_paused=1

        # Tit-for-Tat + Optimistic Unchoke slot allocation every 10s
        if (( ! is_paused && ! TUI_PAUSED && now - last_unchoke >= 10 )); then
            manage_upload_slots "$(( have_cnt >= WANTED_PIECES ? 1 : 0 ))"
            last_unchoke=$now
        fi

        if (( ! is_paused && ! TUI_PAUSED && now - last_announce >= 60 )) && (( active_cnt < MAX_PEERS )); then
            local left=$(( TOTAL_LENGTH - have_cnt * PIECE_LENGTH ))
            (( left < 0 )) && left=0
            announce_all_trackers "" "$cur_dl" "$cur_ul" "$left"
            last_announce=$now
        fi

        # Anti-snubbing rotation every 15s when downloading and slots are full
        if (( ! is_paused && ! TUI_PAUSED && have_cnt < WANTED_PIECES && now - last_rotate >= 15 )); then
            rotate_slow_peers "$active_cnt"
            last_rotate=$now
        fi

        if (( ! is_paused && ! TUI_PAUSED && active_cnt < MAX_PEERS )) && [[ -s "$WORKDIR/peers/known" ]]; then
            sort -u "$WORKDIR/peers/known" -o "$WORKDIR/peers/known" 2>/dev/null || true
            local peer tag cd_ts
            while IFS= read -r peer; do
                [[ -z "$peer" ]] && continue
                (( active_cnt >= MAX_PEERS )) && break
                if [[ "$peer" == \[*\]* ]]; then
                    local _ip="${peer#\[}"; _ip="${_ip%%\]*}"
                    tag="${_ip//:/_}_${peer##*\]:}"
                    ip_is_blocked "$_ip" && continue
                else
                    tag="${peer%:*}_${peer##*:}"
                    ip_is_blocked "${peer%:*}" && continue
                fi
                [[ -f "$WORKDIR/peers/active/$tag" ]] && continue
                if [[ -f "$WORKDIR/peers/cooldown/$tag" ]]; then
                    local cd_dur=90
                    read -r cd_ts cd_dur < "$WORKDIR/peers/cooldown/$tag" 2>/dev/null || { cd_ts=0; cd_dur=90; }
                    [[ -z "$cd_dur" ]] && cd_dur=90
                    (( now - cd_ts < cd_dur )) && continue
                    rm -f "$WORKDIR/peers/cooldown/$tag"
                fi
                peer_worker "$peer" 0 0 &
                active_cnt=$(( active_cnt + 1 ))
            done < "$WORKDIR/peers/known"
        fi

        if [[ -z "$JOB_DIR" ]] && (( TUI_ACTIVE )); then
            tui_poll_key || { cleanup_main INT; return 0; }
        else
            sleep 1
        fi
    done

    cleanup_main DONE
    return 0
}

# ==============================================================================
# Multi-Torrent Session Manager, Queue, Watch Folder, Shared Mux & 2-Level TUI
# ==============================================================================

run_multi_session() {
    SESSION_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sharing_sess.XXXXXX")
    WORKDIR="$SESSION_DIR"
    mkdir -p "$SESSION_DIR/jobs"
    : > "$SESSION_DIR/watch_seen"
    : > "$SESSION_DIR/tui.log"

    local self_path
    self_path=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
    local next_job_num=1
    local -a JOB_IDS=()
    local sel_idx=0
    local detail_job=""   # empty = Level 1 (list), non-empty = Level 2 (job detail)
    local detail_tab=1    # 1=Peers | 2=Logs
    local all_paused=0

    session_save_state() {
        local sf="${1:-$SESSION_FILE}"
        [[ -z "$sf" ]] && return 0
        mkdir -p "${sf%/*}" 2>/dev/null || true
        {
            printf 'SHARING_SESSION_V1\n'
            printf 'CONF|MAX_ACTIVE|%d\n' "$MAX_ACTIVE"
            printf 'CONF|MAX_DL_KBS|%d\n' "$MAX_DL_KBS"
            printf 'CONF|MAX_UL_KBS|%d\n' "$MAX_UL_KBS"
            printf 'CONF|SEED_AFTER|%d\n' "$SEED_AFTER"
            local jid jdir tgt paused_f st_cdl st_cul _x
            for jid in "${JOB_IDS[@]}"; do
                jdir="$SESSION_DIR/jobs/$jid"
                [[ -f "$jdir/removed" || ! -f "$jdir/target" ]] && continue
                IFS= read -r tgt < "$jdir/target"
                paused_f=0; [[ -f "$jdir/paused" ]] && paused_f=1
                st_cdl=0; st_cul=0
                IFS='|' read -r _x _x _x _x _x _x _x _x st_cdl st_cul _x < "$jdir/status" 2>/dev/null || true
                printf 'JOB|%d|%s|%s|%s\n' "$paused_f" "${st_cdl:-0}" "${st_cul:-0}" "$tgt"
            done
        } > "${sf}.tmp" && mv -f "${sf}.tmp" "$sf" 2>/dev/null || true
    }

    session_load_state() {
        local sf="$SESSION_FILE"
        [[ -z "$sf" || ! -f "$sf" ]] && return 0
        local hdr=""
        IFS= read -r hdr < "$sf" || return 0
        [[ "$hdr" != "SHARING_SESSION_V1" ]] && return 0
        local kind a b c d rest loaded=0
        while IFS='|' read -r kind a b c d; do
            if [[ "$kind" == "CONF" ]]; then
                case "$a" in
                    MAX_ACTIVE) [[ "$b" =~ ^[0-9]+$ ]] && MAX_ACTIVE="$b" ;;
                    MAX_DL_KBS) [[ "$b" =~ ^[0-9]+$ ]] && MAX_DL_KBS="$b" ;;
                    MAX_UL_KBS) [[ "$b" =~ ^[0-9]+$ ]] && MAX_UL_KBS="$b" ;;
                    SEED_AFTER) [[ "$b" =~ ^[01]$ ]] && SEED_AFTER="$b" ;;
                esac
            elif [[ "$kind" == "JOB" && -n "$d" ]]; then
                session_add_job "$d"
                local last_jid="${JOB_IDS[${#JOB_IDS[@]}-1]}"
                [[ "$a" == "1" ]] && : > "$SESSION_DIR/jobs/$last_jid/paused"
                loaded=$(( loaded + 1 ))
            fi
        done < "$sf"
        (( loaded > 0 )) && log_ok "Session restored: $loaded torrent(s) from $sf"
    }

    cleanup_session() {
        tui_leave
        [[ -n "$SESSION_DIR" && -d "$SESSION_DIR" ]] || return 0
        session_save_state
        local jid jpid
        for jid in "${JOB_IDS[@]}"; do
            : > "$SESSION_DIR/jobs/$jid/stop" 2>/dev/null || true
            if [[ -f "$SESSION_DIR/jobs/$jid/pid" ]]; then
                read -r jpid < "$SESSION_DIR/jobs/$jid/pid" 2>/dev/null || jpid=""
                [[ -n "$jpid" ]] && kill -TERM "$jpid" 2>/dev/null || true
            fi
        done
        sleep 0.3
        local p
        for p in $(jobs -p 2>/dev/null); do kill_tree "$p" KILL; done
        wait 2>/dev/null || true
        rm -rf "$SESSION_DIR" 2>/dev/null || true
    }
    trap 'cleanup_session; exit 130' INT TERM

    session_add_job() {
        local target="$1"
        local jid
        printf -v jid '%03d' "$next_job_num"
        next_job_num=$(( next_job_num + 1 ))
        local jdir="$SESSION_DIR/jobs/$jid"
        mkdir -p "$jdir"
        printf '%s\n' "$target" > "$jdir/target"
        local disp="${target##*/}"
        [[ "$target" == magnet:* ]] && disp="magnet:${target:20:16}..."
        printf 'QUEUED|%s|?|0.0|0|0|0|0|0|0|0|-1|0|\n' "$disp" > "$jdir/status"
        JOB_IDS+=("$jid")
    }

    session_spawn_job() {
        local jid="$1"
        local jdir="$SESSION_DIR/jobs/$jid"
        local target
        read -r target < "$jdir/target"
        local -a args=(--_job "$jdir" -d "$OUT_DIR" -j "$THREADS" -m "$MAX_PEERS" -p "$LISTEN_PORT")
        (( ! ENABLE_DHT )) && args+=(--no-dht)
        (( ! ENABLE_PEX )) && args+=(--no-pex)
        (( ! ENABLE_RESUME )) && args+=(--no-resume)
        (( SEQUENTIAL )) && args+=(-s)
        (( ! SEED_AFTER )) && args+=(--no-seed)
        (( SUPER_SEED )) && args+=(--super-seed)
        (( ENABLE_UTP )) && args+=(--utp)
        (( UTP_ONLY )) && args+=(--utp-only)
        (( VERBOSE )) && args+=(-v)
        (( TLS_INSECURE )) && args+=(--insecure)
        [[ "$ENCRYPT_MODE" != "off" ]] && args+=(--encrypt "$ENCRYPT_MODE")
        [[ -n "$SELECT_FILTER" ]] && args+=(--select "$SELECT_FILTER")
        [[ -n "$IPFILTER_FILE" ]] && args+=(--ipfilter "$IPFILTER_FILE")
        [[ -n "$PROXY_URL" ]] && args+=(--proxy "$PROXY_URL")
        [[ -n "$BIND_IFACE" ]] && args+=(--interface "$BIND_IFACE")
        (( MAX_UL_KBS > 0 )) && args+=(--max-ul "$MAX_UL_KBS")
        (( MAX_UPLOADS != 4 )) && args+=(--max-uploads "$MAX_UPLOADS")
        (( SEED_RATIO_MILLE > 0 )) && args+=(--seed-ratio "$(printf '%d.%03d' "$(( SEED_RATIO_MILLE / 1000 ))" "$(( SEED_RATIO_MILLE % 1000 ))")")
        (( SEED_TIME_SEC > 0 )) && args+=(--seed-time "${SEED_TIME_SEC}s")
        (( FIRST_LAST )) && args+=(--first-last)
        [[ -n "$PRIORITY_SPEC" ]] && args+=(--priority "$PRIORITY_SPEC")
        [[ -n "$TEMP_DIR" ]] && args+=(--temp-dir "$TEMP_DIR")
        [[ -n "$ON_COMPLETE_CMD" ]] && args+=(--on-complete "$ON_COMPLETE_CMD")
        local mp ws
        for mp in "${MANUAL_PEERS[@]}"; do args+=(--peer "$mp"); done
        for ws in "${WEBSEEDS[@]}"; do args+=(--webseed "$ws"); done
        if (( CUSTOM_DHT_ONLY )); then
            local dn
            for dn in "${DHT_NODES[@]}"; do args+=(--dht-node "$dn"); done
        fi
        args+=("$target")

        "$self_path" "${args[@]}" >/dev/null 2>&1 &
        printf '%d\n' "$!" > "$jdir/pid"
    }

    # Restore persisted session first (if --session FILE provided), then queue any CLI targets
    session_load_state
    local t
    for t in "${TORRENT_INPUTS[@]}"; do
        session_add_job "$t"
    done

    # Start shared incoming listener multiplexer on ONE port for all torrents!
    if (( LISTEN_ENABLED && HAS_SOCAT )); then
        ln -sf "$self_path" "$SESSION_DIR/self.sh"
        printf '%s\n' "$OUT_DIR" > "$SESSION_DIR/incoming_outdir"
        save_incoming_opts "$SESSION_DIR"
        local mux_cmd="bash ${SESSION_DIR}/self.sh --_incoming-mux ${SESSION_DIR}"
        (( ! SEED_AFTER )) && mux_cmd+=" --no-seed"
        (( SUPER_SEED )) && mux_cmd+=" --super-seed"
        (( MAX_UL_KBS > 0 )) && mux_cmd+=" --max-ul ${MAX_UL_KBS}"
        log_info "Multi-torrent listener mux active on TCP port $LISTEN_PORT (socat)"
        socat "TCP-LISTEN:${LISTEN_PORT},reuseaddr,fork" "EXEC:${mux_cmd}" 2>/dev/null &
    fi

    # Optional NAT forwarding once for the whole session
    upnp_map_port 2>/dev/null &
    natpmp_map_port 2>/dev/null &

    tui_enter

    local last_watch=0
    declare -A watch_seen_map=()
    while true; do
        local now
        now=$(date +%s)

        # Scan --watch folder every 2s for new .torrent / .magnet files (pure bash, zero grep!)
        if [[ -n "$WATCH_DIR" && -d "$WATCH_DIR" ]] && (( now - last_watch >= 2 )); then
            last_watch=$now
            shopt -s nullglob
            local wf
            for wf in "$WATCH_DIR"/*.torrent "$WATCH_DIR"/*.magnet; do
                [[ -f "$wf" ]] || continue
                if [[ -z "${watch_seen_map[$wf]:-}" ]]; then
                    watch_seen_map["$wf"]=1
                    if [[ "$wf" == *.magnet ]]; then
                        local mag_uri
                        read -r mag_uri < "$wf"
                        [[ "$mag_uri" == magnet:* ]] && session_add_job "$mag_uri"
                    else
                        session_add_job "$wf"
                    fi
                fi
            done
            shopt -u nullglob
        fi

        # Inspect job states, schedule queue up to MAX_ACTIVE, distribute global MAX_DL_KBS
        local active_dl=0 done_cnt=0 total_jobs=0
        local sum_dl_spd=0 sum_ul_spd=0 sum_peers=0
        local -a running_dl_jobs=() visible_jobs=()
        local jid jdir st_line jst jname jver jpct jhave jwant jdl jul jcdl jcul jp jeta jtot jih jpid

        for jid in "${JOB_IDS[@]}"; do
            jdir="$SESSION_DIR/jobs/$jid"
            [[ -f "$jdir/removed" ]] && continue
            visible_jobs+=("$jid")
            total_jobs=$(( total_jobs + 1 ))
            IFS='|' read -r jst jname jver jpct jhave jwant jdl jul jcdl jcul jp jeta jtot jih < "$jdir/status" 2>/dev/null || continue

            # Check if spawned worker exited
            if [[ -f "$jdir/pid" ]]; then
                read -r jpid < "$jdir/pid" 2>/dev/null || jpid=""
                if [[ -n "$jpid" ]] && ! kill -0 "$jpid" 2>/dev/null; then
                    if [[ "$jst" != "DONE" && "$jst" != "STOPPED" ]]; then
                        jst="DONE"
                        printf '%s|%s|%s|%s|%s|%s|0|0|%s|%s|0|0|%s|%s\n' \
                            "$jst" "$jname" "$jver" "$jpct" "$jhave" "$jwant" "$jcdl" "$jcul" "$jtot" "$jih" > "$jdir/status"
                    fi
                fi
            fi

            if [[ "$jst" == "DL" || "$jst" == "META" ]]; then
                active_dl=$(( active_dl + 1 ))
                running_dl_jobs+=("$jid")
            elif [[ "$jst" == "DONE" || "$jst" == "STOPPED" ]]; then
                done_cnt=$(( done_cnt + 1 ))
            fi
            sum_dl_spd=$(( sum_dl_spd + ${jdl:-0} ))
            sum_ul_spd=$(( sum_ul_spd + ${jul:-0} ))
            sum_peers=$(( sum_peers + ${jp:-0} ))
        done

        # Spawn QUEUED jobs up to MAX_ACTIVE
        for jid in "${JOB_IDS[@]}"; do
            (( active_dl >= MAX_ACTIVE )) && break
            jdir="$SESSION_DIR/jobs/$jid"
            [[ -f "$jdir/removed" || -f "$jdir/pid" ]] && continue
            IFS='|' read -r jst _ < "$jdir/status" 2>/dev/null || continue
            if [[ "$jst" == "QUEUED" ]]; then
                session_spawn_job "$jid"
                active_dl=$(( active_dl + 1 ))
                running_dl_jobs+=("$jid")
            fi
        done

        # Distribute global MAX_DL_KBS across active downloading jobs
        if (( MAX_DL_KBS > 0 && ${#running_dl_jobs[@]} > 0 )); then
            local share=$(( MAX_DL_KBS / ${#running_dl_jobs[@]} ))
            (( share < 10 )) && share=10
            for jid in "${running_dl_jobs[@]}"; do
                printf '%d\n' "$share" > "$SESSION_DIR/jobs/$jid/max_dl"
            done
        fi

        (( total_jobs > 0 && sel_idx >= total_jobs )) && sel_idx=$(( total_jobs - 1 ))
        (( sel_idx < 0 )) && sel_idx=0

        # Draw UI (TUI or clean CLI multi-line status)
        if (( TUI_ACTIVE )); then
            local rows=24 cols=80
            read -r rows cols < <(stty size </dev/tty 2>/dev/null || echo "24 80")
            (( cols < 70 )) && cols=70
            (( rows < 16 )) && rows=16
            local hline row=1 _ln footer_row=$rows max_body_row=$(( rows - 1 ))
            hline=$(tui_repeat "$G_H" "$(( cols - 2 ))")
            TUI_FRAME=""

            if [[ -z "$detail_job" ]]; then
                # === LEVEL 1: MULTI-TORRENT LIST ===
                local hdr_txt="SHaring v$VERSION - Multi-Torrent Session | Jobs:$total_jobs Active:$active_dl/$MAX_ACTIVE | ${G_DL}$(format_bytes "$sum_dl_spd")/s ${G_UL}$(format_bytes "$sum_ul_spd")/s | P:$sum_peers"
                printf -v _ln '%s %-*s %s' "$C_HDR" "$(( cols - 2 ))" "${hdr_txt:0:$(( cols - 2 ))}" "$C_RST"
                tui_row $(( row++ )) "$_ln"
                printf -v _ln ' %s%-4s %-7s %-24s %-14s %6s %10s %10s %5s %7s%s' \
                    "$C_BOLD$C_BOX" "#" "STATE" "NAME" "PROGRESS" "%" "DL/s" "UL/s" "PEERS" "ETA" "$C_RST"
                tui_row $(( row++ )) "$_ln"
                tui_row $(( row++ )) "${C_BOX}${G_H}${hline}${G_H}${C_RST}"

                local idx=0
                for jid in "${JOB_IDS[@]}"; do
                    jdir="$SESSION_DIR/jobs/$jid"
                    [[ -f "$jdir/removed" ]] && continue
                    IFS='|' read -r jst jname jver jpct jhave jwant jdl jul jcdl jcul jp jeta jtot jih < "$jdir/status" 2>/dev/null || continue
                    if (( row <= max_body_row )); then
                        local pct_i="${jpct%.*}"
                        local f=$(( pct_i * 12 / 100 ))
                        local e=$(( 12 - f ))
                        local pbar="[${C_GRN}$(tui_repeat "$G_MAP_H" "$f")${C_DIM}$(tui_repeat "$G_MAP_M" "$e")${C_RST}]"
                        local pbar_sel="[$(tui_repeat "$G_MAP_H" "$f")$(tui_repeat "$G_MAP_M" "$e")]"
                        local scol="$C_CYN"
                        case "$jst" in
                            DONE|SEED) scol="$C_GRN_B" ;;
                            PAUSED)    scol="$C_YEL" ;;
                            QUEUED)    scol="$C_DIM" ;;
                        esac
                        if (( idx == sel_idx )); then
                            printf -v _ln '%s>%-3s %-7s %-24s %s %5s%% %10s %10s %5s %7s%s' \
                                "$C_SEL" "$jid" "$jst" "${jname:0:24}" "$pbar_sel" "$jpct" \
                                "$(format_bytes "${jdl:-0}")" "$(format_bytes "${jul:-0}")" \
                                "${jp:-0}" "$(format_eta "${jeta:--1}")" "$C_RST"
                        else
                            printf -v _ln ' %-3s %s%-7s%s %-24s %s %5s%% %10s %10s %5s %7s' \
                                "$jid" "$scol" "$jst" "$C_RST" "${jname:0:24}" "$pbar" "$jpct" \
                                "$(format_bytes "${jdl:-0}")" "$(format_bytes "${jul:-0}")" \
                                "${jp:-0}" "$(format_eta "${jeta:--1}")"
                        fi
                        tui_row $(( row++ )) "$_ln"
                    fi
                    idx=$(( idx + 1 ))
                done
                while (( row <= max_body_row )); do tui_row $(( row++ )) ""; done
                local ftr_m="[j/k]Sel [Enter]Info [p]Pause [P]All [n]Add [x]Rm [:/M-x]Cmd [q]Quit"
                [[ -n "$TUI_CMD_MSG" ]] && (( now - TUI_CMD_MSG_TS < 4 )) && ftr_m="$TUI_CMD_MSG"
                printf -v _ln '%s %-*s %s' "$C_FTR" "$(( cols - 2 ))" "${ftr_m:0:$(( cols - 2 ))}" "$C_RST"
                tui_row "$footer_row" "$_ln"
            else
                # === LEVEL 2: SELECTED JOB DETAIL VIEW ===
                jdir="$SESSION_DIR/jobs/$detail_job"
                IFS='|' read -r jst jname jver jpct jhave jwant jdl jul jcdl jcul jp jeta jtot jih < "$jdir/status" 2>/dev/null || true
                printf -v _ln '%s %-*s %s' "$C_HDR" "$(( cols - 2 ))" "Job #$detail_job - $jname [v$jver | $jst | $jpct%]" "$C_RST"
                tui_row $(( row++ )) "$_ln"
                printf -v _ln ' %sHash:%s %s   %sDL:%s %s/s   %sUL:%s %s/s   %sETA:%s %s   %sPeers:%s %s' \
                    "$C_DIM" "$C_RST" "${jih:--}" "$C_CYN" "$C_RST" "$(format_bytes "${jdl:-0}")" \
                    "$C_MAG" "$C_RST" "$(format_bytes "${jul:-0}")" "$C_YEL" "$C_RST" "$(format_eta "${jeta:--1}")" \
                    "$C_DIM" "$C_RST" "${jp:-0}"
                tui_row $(( row++ )) "$_ln"

                local pmap="" mi p_idx map_w=$(( cols - 16 ))
                (( map_w > 70 )) && map_w=70
                local nw="${jwant:-0}"
                if (( nw > 0 )); then
                    (( map_w > nw )) && map_w=$nw
                    for (( mi = 0; mi < map_w; mi++ )); do
                        p_idx=$(( mi * nw / map_w ))
                        if [[ -f "$jdir/pieces/have/$p_idx" ]]; then pmap+="${C_GRN}${G_MAP_H}${C_RST}"
                        elif [[ -d "$jdir/pieces/lock/$p_idx" || -d "$jdir/pieces/wip/$p_idx" ]]; then pmap+="${C_YEL}${G_MAP_W}${C_RST}"
                        else pmap+="${C_DIM}${G_MAP_M}${C_RST}"; fi
                    done
                fi
                tui_row $(( row++ )) " ${C_DIM}Pieces (${jhave:-0}/${nw}):${C_RST} ${pmap}"
                tui_row $(( row++ )) "${C_BOX}${G_H}${hline}${G_H}${C_RST}"

                local t1=" 1:Peers " t2=" 2:Logs "
                (( detail_tab == 1 )) && t1="${C_TAB} 1:Peers ${C_RST}"
                (( detail_tab == 2 )) && t2="${C_TAB} 2:Logs ${C_RST}"
                tui_row $(( row++ )) " ${t1}  ${t2}"

                if (( detail_tab == 1 )); then
                    printf -v _ln ' %s%-22s %-20s %-9s %-10s %-10s%s' "$C_BOLD$C_BOX" "PEER ADDRESS" "CLIENT" "FLAGS" "DL" "UL" "$C_RST"
                    tui_row $(( row++ )) "$_ln"
                    local af ptag p_addr p_cli p_fl p_dl p_ul p_pc
                    for af in "$jdir"/peers/active/*; do
                        (( row > max_body_row )) && break
                        [[ -f "$af" ]] || continue
                        ptag="${af##*/}"
                        p_addr="${ptag//_/:}"; p_cli="Connecting..."; p_fl="-"; p_dl=0; p_ul=0; p_pc=0
                        [[ -f "$jdir/peers/info/$ptag" ]] && IFS='|' read -r p_addr p_cli p_fl p_dl p_ul p_pc _ < "$jdir/peers/info/$ptag" 2>/dev/null || true
                        printf -v _ln ' %-22s %s%-20s%s %s%-9s%s %s%-10s%s %s%-10s%s' \
                            "${p_addr:0:22}" "$C_WHT" "${p_cli:0:20}" "$C_RST" "$C_BOLD$C_CYN" "${p_fl:0:9}" "$C_RST" \
                            "$C_CYN" "$(format_bytes "$p_dl")" "$C_RST" "$C_MAG" "$(format_bytes "$p_ul")" "$C_RST"
                        tui_row $(( row++ )) "$_ln"
                    done
                else
                    local b_rows=$(( max_body_row - row + 1 )) ll lc
                    (( b_rows < 1 )) && b_rows=1
                    while IFS= read -r ll; do
                        (( row > max_body_row )) && break
                        lc="$C_WHT"
                        [[ "$ll" == *"[OK]"* ]] && lc="$C_GRN_B"
                        [[ "$ll" == *"[WARN]"* ]] && lc="$C_YEL"
                        [[ "$ll" == *"[ERR]"* ]] && lc="$C_RED"
                        [[ "$ll" == *"[INFO]"* ]] && lc="$C_CYN"
                        tui_row $(( row++ )) " ${lc}${ll}${C_RST}"
                    done < <(tail -n "$b_rows" "$jdir/tui.log" 2>/dev/null)
                fi
                while (( row <= max_body_row )); do tui_row $(( row++ )) ""; done
                local ftr_d="[b/Esc]Back  [1/2]Tabs  [p]Pause/Resume  [:/M-x]Cmd  [q]Quit All"
                [[ -n "$TUI_CMD_MSG" ]] && (( now - TUI_CMD_MSG_TS < 4 )) && ftr_d="$TUI_CMD_MSG"
                printf -v _ln '%s %-*s %s' "$C_FTR" "$(( cols - 2 ))" "${ftr_d:0:$(( cols - 2 ))}" "$C_RST"
                tui_row "$footer_row" "$_ln"
            fi
            printf '%s' "$TUI_FRAME" >&"$TUI_FD"
        elif (( ! QUIET )); then
            printf '\r\033[K[MULTI] Jobs:%d (Done:%d Active:%d/%d) | D:%s/s U:%s/s | Peers:%d' \
                "$total_jobs" "$done_cnt" "$active_dl" "$MAX_ACTIVE" \
                "$(format_bytes "$sum_dl_spd")" "$(format_bytes "$sum_ul_spd")" "$sum_peers" >&2
        fi

        # Exit when all jobs are DONE (unless --seed or --watch is active)
        if (( total_jobs > 0 && done_cnt >= total_jobs && ! SEED_AFTER )) && [[ -z "$WATCH_DIR" ]]; then
            (( ! QUIET && ! TUI_ACTIVE )) && printf '\n' >&2
            log_ok "All $total_jobs torrent(s) completed!"
            break
        fi

        # Poll keys at 4 FPS in TUI mode, or sleep 1 in CLI mode
        if (( TUI_ACTIVE )); then
            local key=""
            local multi_cmds="help add remove max-active max-dl max-ul pause resume inspect back watch seed save-session ascii color quit"
            _multi_exec_cmd() {
                local raw="$1"
                raw="${raw#"${raw%%[![:space:]]*}"}"
                raw="${raw%"${raw##*[![:space:]]}"}"
                [[ -z "$raw" ]] && return 0
                local mcmd ma1 mrest
                read -r mcmd ma1 mrest <<< "$raw"
                local mfull="${raw#"$mcmd"}"
                mfull="${mfull#"${mfull%%[![:space:]]*}"}"
                mcmd="${mcmd,,}"
                local cur_j="${detail_job:-${visible_jobs[sel_idx]:-}}"
                case "$mcmd" in
                    q|quit|exit) tui_cmd_set_msg "Quitting session..."; return 1 ;;
                    h|help|\?)
                        tui_show_help "$ma1" ;;
                    add)
                        if [[ -n "$mfull" ]]; then
                            session_add_job "$mfull"
                            tui_cmd_set_msg "Added job: ${mfull##*/}"
                        else tui_cmd_set_msg "Usage: :add <torrent|magnet>"; fi ;;
                    rm|remove|del)
                        local tid="${ma1:-$cur_j}"
                        if [[ -n "$tid" && -d "$SESSION_DIR/jobs/$tid" ]]; then
                            : > "$SESSION_DIR/jobs/$tid/stop"
                            : > "$SESSION_DIR/jobs/$tid/removed"
                            if [[ -f "$SESSION_DIR/jobs/$tid/pid" ]]; then
                                local kp; read -r kp < "$SESSION_DIR/jobs/$tid/pid" 2>/dev/null || kp=""
                                [[ -n "$kp" ]] && kill -TERM "$kp" 2>/dev/null || true
                            fi
                            [[ "$detail_job" == "$tid" ]] && detail_job=""
                            tui_cmd_set_msg "Removed job #$tid"
                        else tui_cmd_set_msg "Job not found: ${tid:-none}"; fi ;;
                    max-active)
                        if [[ "$ma1" =~ ^[0-9]+$ ]] && (( ma1 >= 1 )); then
                            MAX_ACTIVE="$ma1"; tui_cmd_set_msg "Max active jobs: $MAX_ACTIVE"
                        else tui_cmd_set_msg "Usage: :max-active <N>"; fi ;;
                    max-dl|dl)
                        if [[ "$ma1" == "inf" || "$ma1" == "0" ]]; then
                            MAX_DL_KBS=0
                            for jid in "${JOB_IDS[@]}"; do printf '0\n' > "$SESSION_DIR/jobs/$jid/max_dl" 2>/dev/null || true; done
                            tui_cmd_set_msg "Global DL limit: unlimited"
                        elif [[ "$ma1" =~ ^[0-9]+$ ]]; then
                            MAX_DL_KBS="$ma1"; tui_cmd_set_msg "Global DL limit: ${MAX_DL_KBS} KiB/s"
                        else tui_cmd_set_msg "Usage: :max-dl <KiB/s|0|inf>"; fi ;;
                    max-ul|ul)
                        if [[ "$ma1" == "inf" || "$ma1" == "0" ]]; then MAX_UL_KBS=0
                        elif [[ "$ma1" =~ ^[0-9]+$ ]]; then MAX_UL_KBS="$ma1"
                        else tui_cmd_set_msg "Usage: :max-ul <KiB/s|0|inf>"; return 0; fi
                        for jid in "${JOB_IDS[@]}"; do printf '%d\n' "$MAX_UL_KBS" > "$SESSION_DIR/jobs/$jid/max_ul" 2>/dev/null || true; done
                        tui_cmd_set_msg "Global UL limit: $( (( MAX_UL_KBS > 0 )) && echo "${MAX_UL_KBS} KiB/s" || echo unlimited )" ;;
                    pause)
                        if [[ "$ma1" == "all" ]]; then
                            all_paused=1
                            for jid in "${JOB_IDS[@]}"; do : > "$SESSION_DIR/jobs/$jid/paused"; done
                            tui_cmd_set_msg "Paused all jobs"
                        else
                            local tid="${ma1:-$cur_j}"
                            [[ -n "$tid" && -d "$SESSION_DIR/jobs/$tid" ]] && { : > "$SESSION_DIR/jobs/$tid/paused"; tui_cmd_set_msg "Paused #$tid"; }
                        fi ;;
                    resume|unpause)
                        if [[ "$ma1" == "all" ]]; then
                            all_paused=0
                            for jid in "${JOB_IDS[@]}"; do rm -f "$SESSION_DIR/jobs/$jid/paused"; done
                            tui_cmd_set_msg "Resumed all jobs"
                        else
                            local tid="${ma1:-$cur_j}"
                            [[ -n "$tid" && -d "$SESSION_DIR/jobs/$tid" ]] && { rm -f "$SESSION_DIR/jobs/$tid/paused"; tui_cmd_set_msg "Resumed #$tid"; }
                        fi ;;
                    inspect)
                        local tid="${ma1:-$cur_j}"
                        [[ -n "$tid" && -d "$SESSION_DIR/jobs/$tid" ]] && detail_job="$tid" ;;
                    back) detail_job="" ;;
                    watch)
                        if [[ "$ma1" == "off" || "$ma1" == "none" ]]; then
                            WATCH_DIR=""; tui_cmd_set_msg "Watch folder disabled"
                        elif [[ -d "$mfull" ]]; then
                            WATCH_DIR="$mfull"; tui_cmd_set_msg "Watching: $WATCH_DIR"
                        else tui_cmd_set_msg "Dir not found: $mfull"; fi ;;
                    seed)
                        case "${ma1,,}" in
                            on|1) SEED_AFTER=1 ;; off|0) SEED_AFTER=0 ;; "") SEED_AFTER=$(( 1 - SEED_AFTER )) ;;
                        esac
                        tui_cmd_set_msg "Seed after DL: $( (( SEED_AFTER )) && echo ON || echo OFF )" ;;
                    save-session)
                        local sdst="${mfull:-${SESSION_FILE:-${OUT_DIR%/}/sharing.session}}"
                        SESSION_FILE="$sdst"
                        session_save_state "$sdst"
                        tui_cmd_set_msg "Session saved: $sdst" ;;
                    ascii)
                        case "${ma1,,}" in
                            on|1) TUI_FORCE_ASCII=1 ;; off|0) TUI_FORCE_ASCII=0 ;; "") TUI_FORCE_ASCII=$(( 1 - T_ASCII )) ;;
                        esac
                        tui_init_theme; tui_cmd_set_msg "Glyphs: $( (( T_ASCII )) && echo ASCII || echo Unicode )" ;;
                    color|colour)
                        case "${ma1,,}" in
                            off|0|mono) TUI_NO_COLOR=1; tui_init_theme ;;
                            16) TUI_NO_COLOR=0; NO_COLOR="" COLORTERM="" TERM=xterm tui_init_theme ;;
                            256|on) TUI_NO_COLOR=0; NO_COLOR="" COLORTERM=truecolor TERM=xterm-256color tui_init_theme ;;
                        esac
                        tui_cmd_set_msg "Color tier: ${T_COLOR}" ;;
                    *) tui_cmd_set_msg "Unknown command: :$mcmd (try :help)" ;;
                esac
                return 0
            }

            if tui_read_key 0.25; then
                key="$REPLY"
                # Fully drain ESC/CSI/mouse/Kitty-u sequences (arrows, wheel, Emacs M-x, any layout)
                if [[ "$key" == $'\033' ]]; then
                    tui_drain_esc
                    if [[ "$REPLY" == KEY:* ]]; then
                        key="${REPLY#KEY:}"
                    else
                        case "$REPLY" in
                            UP)    key="k" ;;
                            DOWN)  key="j" ;;
                            ALT_X)
                                if tui_read_cmd "M-x " "$multi_cmds"; then
                                    _multi_exec_cmd "$REPLY" || break
                                fi
                                key="" ;;
                            ESC)   key="b" ;;
                            *)     key="" ;;
                        esac
                    fi
                fi
                local cur_jid="${visible_jobs[sel_idx]:-}"
                case "$key" in
                    ":")
                        if tui_read_cmd ":" "$multi_cmds"; then
                            _multi_exec_cmd "$REPLY" || break
                        fi ;;
                    "?") tui_show_help ;;
                    q|Q) break ;;
                    j|J) [[ -z "$detail_job" ]] && (( sel_idx + 1 < total_jobs )) && sel_idx=$(( sel_idx + 1 )) ;;
                    k|K) [[ -z "$detail_job" ]] && (( sel_idx > 0 )) && sel_idx=$(( sel_idx - 1 )) ;;
                    ""|$'\n'|$'\r') [[ -z "$detail_job" && -n "$cur_jid" ]] && detail_job="$cur_jid" ;;
                    b|B) detail_job="" ;;
                    1) detail_tab=1 ;;
                    2) detail_tab=2 ;;
                    p)
                        local tj="${detail_job:-$cur_jid}"
                        if [[ -n "$tj" ]]; then
                            if [[ -f "$SESSION_DIR/jobs/$tj/paused" ]]; then rm -f "$SESSION_DIR/jobs/$tj/paused"
                            else : > "$SESSION_DIR/jobs/$tj/paused"; fi
                        fi ;;
                    P)
                        all_paused=$(( 1 - all_paused ))
                        for jid in "${JOB_IDS[@]}"; do
                            if (( all_paused )); then : > "$SESSION_DIR/jobs/$jid/paused"
                            else rm -f "$SESSION_DIR/jobs/$jid/paused"; fi
                        done ;;
                    n|N)
                        if [[ -z "$detail_job" ]]; then
                            stty echo icanon </dev/tty 2>/dev/null || true
                            printf '\033[?25h\nAdd torrent path or magnet URI: ' >&"$TUI_FD"
                            local new_t=""
                            IFS= read -r new_t </dev/tty 2>/dev/null || true
                            stty -echo -icanon min 0 time 0 </dev/tty 2>/dev/null || true
                            printf '\033[?25l\033[2J\033[H' >&"$TUI_FD"
                            [[ -n "$new_t" ]] && session_add_job "$new_t"
                        fi ;;
                    x|X)
                        if [[ -z "$detail_job" && -n "$cur_jid" ]]; then
                            : > "$SESSION_DIR/jobs/$cur_jid/stop"
                            : > "$SESSION_DIR/jobs/$cur_jid/removed"
                            if [[ -f "$SESSION_DIR/jobs/$cur_jid/pid" ]]; then
                                local kp; read -r kp < "$SESSION_DIR/jobs/$cur_jid/pid" 2>/dev/null || kp=""
                                [[ -n "$kp" ]] && kill -TERM "$kp" 2>/dev/null || true
                            fi
                        fi ;;
                esac
            fi
        else
            sleep 1
        fi
    done

    cleanup_session
    return 0
}

# ==============================================================================
# --info & --verify Modes
# ==============================================================================

run_info() {
    load_torrent "$TORRENT_INPUT" || return 1
    printf 'Name:          %s\n' "$TORRENT_NAME"
    printf 'Version:       BitTorrent v%s\n' "$TORRENT_VERSION"
    [[ -n "$INFO_HASH_V1" ]] && printf 'Info Hash v1:  %s\n' "$INFO_HASH_V1"
    [[ -n "$INFO_HASH_V2" ]] && printf 'Info Hash v2:  %s\n' "$INFO_HASH_V2"
    printf 'Total Size:    %s (%d bytes)' "$(format_bytes "$REAL_TOTAL_LENGTH")" "$REAL_TOTAL_LENGTH"
    if (( TOTAL_LENGTH > REAL_TOTAL_LENGTH )); then
        printf ' [+ %s BEP 47 padding]\n' "$(format_bytes "$(( TOTAL_LENGTH - REAL_TOTAL_LENGTH ))")"
    else
        printf '\n'
    fi
    printf 'Piece Length:  %s (%d bytes)\n' "$(format_bytes "$PIECE_LENGTH")" "$PIECE_LENGTH"
    printf 'Pieces:        %d\n' "$NUM_PIECES"
    printf 'Private:       %s\n' "$( (( TORRENT_PRIVATE )) && echo yes || echo no )"
    [[ -n "$TORRENT_CREATED_BY" ]] && printf 'Created By:    %s\n' "$TORRENT_CREATED_BY"
    [[ -n "$TORRENT_COMMENT" ]] && printf 'Comment:       %s\n' "$TORRENT_COMMENT"
    if [[ -n "$TORRENT_CREATION_DATE" && "$TORRENT_CREATION_DATE" =~ ^[0-9]+$ ]]; then
        printf 'Created:       %s\n' "$(date -d "@$TORRENT_CREATION_DATE" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || echo "$TORRENT_CREATION_DATE")"
    fi

    printf 'Trackers (%d):\n' "${#TRACKERS[@]}"
    local tr
    for tr in "${TRACKERS[@]}"; do printf '  - %s\n' "$tr"; done

    if (( ${#WEBSEEDS[@]} > 0 )); then
        printf 'WebSeeds (%d):\n' "${#WEBSEEDS[@]}"
        local ws
        for ws in "${WEBSEEDS[@]}"; do printf '  - %s\n' "$ws"; done
    fi

    printf 'Files (%d):\n' "${REAL_NUM_FILES:-$NUM_FILES}"
    local i
    for (( i = 0; i < NUM_FILES; i++ )); do
        (( FILE_IS_PAD[i] )) && continue
        if [[ -n "${FILE_V2_ROOTS[i]:-}" ]]; then
            printf '  [%d] %s (%s) [root: %s...]\n' "$i" "${FILE_PATHS[i]}" "$(format_bytes "${FILE_LENGTHS[i]}")" "${FILE_V2_ROOTS[i]:0:16}"
        else
            printf '  [%d] %s (%s)\n' "$i" "${FILE_PATHS[i]}" "$(format_bytes "${FILE_LENGTHS[i]}")"
        fi
    done
    return 0
}

run_verify() {
    WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/sharing_verify.XXXXXX")
    mkdir -p "$WORKDIR/pieces/have"
    load_torrent "$TORRENT_INPUT" || { rm -rf "$WORKDIR"; return 1; }
    verify_existing_pieces
    local have_cnt
    have_cnt=$(ls -1 "$WORKDIR/pieces/have" 2>/dev/null | wc -l)
    rm -rf "$WORKDIR"
    if (( have_cnt == WANTED_PIECES )); then
        log_ok "ALL $WANTED_PIECES/$WANTED_PIECES wanted pieces passed verification (v$TORRENT_VERSION)!"
        return 0
    else
        log_err "Incomplete or corrupted: $have_cnt/$WANTED_PIECES pieces valid."
        return 1
    fi
}

# ==============================================================================
# --create Mode (v1, BEP 52 v2, Hybrid, WebSeeds, Parallel Hashing)
# ==============================================================================

write_v2_file_tree_benc() {
    local -n _rels=$1 _sizes=$2 _roots=$3
    local prefix="$4"
    declare -A child_is_file=() child_idx=()
    local -a children=()
    local i r rest head
    for (( i = 0; i < ${#_rels[@]}; i++ )); do
        r="${_rels[i]}"
        if [[ -n "$prefix" ]]; then
            [[ "$r" == "${prefix}/"* ]] || continue
            rest="${r#${prefix}/}"
        else rest="$r"; fi
        if [[ "$rest" == */* ]]; then
            head="${rest%%/*}"
            if [[ -z "${child_is_file[$head]:-}" ]]; then
                child_is_file["$head"]=0; children+=("$head")
            fi
        else
            child_is_file["$rest"]=1; child_idx["$rest"]=$i; children+=("$rest")
        fi
    done
    mapfile -t children < <(printf '%s\n' "${children[@]}" | sort)

    printf 'd'
    local sorted_child
    for sorted_child in "${children[@]}"; do
        [[ -z "$sorted_child" ]] && continue
        benc_write_str "$sorted_child"
        if (( child_is_file[$sorted_child] )); then
            local ci="${child_idx[$sorted_child]}"
            local flen="${_sizes[ci]}"
            local froot="${_roots[ci]}"
            printf 'd0:d'
            benc_write_str "length"; benc_write_int "$flen"
            if (( flen > 0 )); then benc_write_str "pieces root"; printf '32:'; hex_to_bin "$froot"; fi
            printf 'ee'
        else
            write_v2_file_tree_benc "$1" "$2" "$3" "${prefix:+$prefix/}$sorted_child"
        fi
    done
    printf 'e'
}

run_create() {
    [[ ! -e "$CREATE_SRC" ]] && { log_err "Source path not found: $CREATE_SRC"; return 1; }
    local src="${CREATE_SRC%/}"
    local base_name="${src##*/}"
    [[ -z "$CREATE_OUT" ]] && CREATE_OUT="${base_name}.torrent"
    local plen=$(( CREATE_PIECE_KB * 1024 ))

    if [[ "$CREATE_VER" != "v1" ]] && (( plen < 16384 || (plen & (plen - 1)) != 0 )); then
        log_err "BitTorrent v2/hybrid requires --piece-kb to be a power of 2 >= 16"
        return 1
    fi

    local tmp_dir
    tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/sharing_mk.XXXXXX")

    local is_dir=0 total_sz=0
    local -a src_files=() src_rel=() src_sizes=()

    if [[ -d "$src" ]]; then
        is_dir=1
        shopt -s globstar nullglob
        local f
        local -a raw_files=()
        for f in "$src"/**; do [[ -f "$f" ]] && raw_files+=("$f"); done
        shopt -u globstar nullglob
        mapfile -t raw_files < <(printf '%s\n' "${raw_files[@]}" | sort)
        for f in "${raw_files[@]}"; do
            [[ -z "$f" ]] && continue
            src_files+=("$f"); src_rel+=("${f#$src/}")
            local fsz; fsz=$(stat -c %s "$f")
            src_sizes+=("$fsz"); total_sz=$(( total_sz + fsz ))
        done
        (( ${#src_files[@]} == 0 )) && { log_err "Directory contains no files: $src"; rm -rf "$tmp_dir"; return 1; }
    else
        src_files+=("$src"); src_rel+=("$base_name")
        src_sizes+=("$(stat -c %s "$src")"); total_sz="${src_sizes[0]}"
    fi

    log_info "Creating BitTorrent $CREATE_VER torrent ($(format_bytes "$total_sz"), piece $(format_bytes "$plen"), $THREADS threads)..."

    local -a v2_roots=()
    declare -A v2_layers=()
    if [[ "$CREATE_VER" == "v2" || "$CREATE_VER" == "hybrid" ]]; then
        local blocks_per_piece=$(( plen / BLOCK_SIZE )) bpp_h=0 tmp_b=$(( plen / BLOCK_SIZE ))
        while (( tmp_b > 1 )); do tmp_b=$(( tmp_b / 2 )); bpp_h=$(( bpp_h + 1 )); done
        local piece_zero_h
        piece_zero_h=$(merkle_zero_hash "$bpp_h")

        local fi
        for (( fi = 0; fi < ${#src_files[@]}; fi++ )); do
            local fsz="${src_sizes[fi]}"
            (( fsz == 0 )) && { v2_roots[fi]=""; continue; }
            local fpcs=$(( (fsz + plen - 1) / plen ))
            local fworkers=$(( THREADS < fpcs ? THREADS : fpcs ))
            (( fworkers < 1 )) && fworkers=1
            local w
            for (( w = 0; w < fworkers; w++ )); do
                (
                    local pidx p_off p_sz pt="$tmp_dir/v2p_${fi}_${w}.bin"
                    for (( pidx = w; pidx < fpcs; pidx += fworkers )); do
                        p_off=$(( pidx * plen ))
                        p_sz=$(( fsz - p_off )); (( p_sz > plen )) && p_sz=$plen
                        dd if="${src_files[fi]}" of="$pt" bs=65536 iflag=skip_bytes,count_bytes \
                            skip="$p_off" count="$p_sz" 2>/dev/null
                        local ph
                        if (( fpcs == 1 )); then ph=$(merkle_hash_piece_file "$pt" "$p_sz" 0)
                        else ph=$(merkle_hash_piece_file "$pt" "$p_sz" "$blocks_per_piece"); fi
                        printf '%s' "$ph" > "$tmp_dir/v2h_${fi}_${pidx}"
                    done
                    rm -f "$pt"
                ) &
            done
            wait

            local -a f_piece_hashes=()
            local layer_hex="" pidx ph
            for (( pidx = 0; pidx < fpcs; pidx++ )); do
                read -r ph < "$tmp_dir/v2h_${fi}_${pidx}"
                f_piece_hashes+=("$ph"); layer_hex+="$ph"
            done
            if (( fpcs == 1 )); then v2_roots[fi]="${f_piece_hashes[0]}"
            else
                local root_h
                root_h=$(merkle_reduce_hashes f_piece_hashes "$piece_zero_h")
                v2_roots[fi]="$root_h"; v2_layers["$root_h"]="$layer_hex"
            fi
        done
    fi

    local pieces_bin="$tmp_dir/pieces_v1.bin"
    local -a v1_paths=() v1_sizes=()
    if [[ "$CREATE_VER" == "v1" || "$CREATE_VER" == "hybrid" ]]; then
        : > "$pieces_bin"
        local stream_file="$tmp_dir/v1_stream.bin"
        : > "$stream_file"
        local fi
        for (( fi = 0; fi < ${#src_files[@]}; fi++ )); do
            cat "${src_files[fi]}" >> "$stream_file"
            v1_paths+=("${src_rel[fi]}"); v1_sizes+=("${src_sizes[fi]}")
            if [[ "$CREATE_VER" == "hybrid" ]] && (( is_dir && fi < ${#src_files[@]} - 1 )); then
                local rem=$(( src_sizes[fi] % plen ))
                if (( rem > 0 )); then
                    local pad=$(( plen - rem ))
                    dd if=/dev/zero bs=65536 iflag=count_bytes count="$pad" >> "$stream_file" 2>/dev/null
                    v1_paths+=(".pad/${pad}"); v1_sizes+=("$pad")
                fi
            fi
        done
        local v1_total num_pcs_v1 workers w
        v1_total=$(stat -c %s "$stream_file")
        num_pcs_v1=$(( (v1_total + plen - 1) / plen ))
        workers=$(( THREADS < num_pcs_v1 ? THREADS : num_pcs_v1 )); (( workers < 1 )) && workers=1
        for (( w = 0; w < workers; w++ )); do
            (
                local idx sha
                for (( idx = w; idx < num_pcs_v1; idx += workers )); do
                    sha=$(dd if="$stream_file" bs=65536 iflag=skip_bytes,count_bytes \
                        skip="$(( idx * plen ))" count="$plen" 2>/dev/null | sha1sum | cut -d' ' -f1)
                    hex_to_bin "$sha" > "$tmp_dir/v1h_${idx}"
                done
            ) &
        done
        wait
        local idx
        for (( idx = 0; idx < num_pcs_v1; idx++ )); do cat "$tmp_dir/v1h_${idx}" >> "$pieces_bin"; done
    fi

    {
        printf 'd'
        if (( ${#CREATE_TRACKERS[@]} > 0 )); then
            benc_write_str "announce"; benc_write_str "${CREATE_TRACKERS[0]}"
            if (( ${#CREATE_TRACKERS[@]} > 1 )); then
                benc_write_str "announce-list"; printf 'l'
                local tr
                for tr in "${CREATE_TRACKERS[@]}"; do printf 'l'; benc_write_str "$tr"; printf 'e'; done
                printf 'e'
            fi
        fi
        benc_write_str "created by"; benc_write_str "SHaring/$VERSION"
        benc_write_str "creation date"; benc_write_int "$(date +%s)"

        benc_write_str "info"; printf 'd'
        if [[ "$CREATE_VER" == "v2" ]]; then
            benc_write_str "file tree"; write_v2_file_tree_benc src_rel src_sizes v2_roots ""
            benc_write_str "meta version"; benc_write_int 2
            benc_write_str "name"; benc_write_str "$base_name"
            benc_write_str "piece length"; benc_write_int "$plen"
        elif [[ "$CREATE_VER" == "hybrid" ]]; then
            benc_write_str "file tree"; write_v2_file_tree_benc src_rel src_sizes v2_roots ""
            if (( is_dir )); then
                benc_write_str "files"; printf 'l'
                local i comp
                for (( i = 0; i < ${#v1_paths[@]}; i++ )); do
                    printf 'd'
                    [[ "${v1_paths[i]}" == .pad/* ]] && { benc_write_str "attr"; benc_write_str "p"; }
                    benc_write_str "length"; benc_write_int "${v1_sizes[i]}"
                    benc_write_str "path"; printf 'l'
                    local IFS='/'; for comp in ${v1_paths[i]}; do benc_write_str "$comp"; done; unset IFS
                    printf 'ee'
                done
                printf 'e'
            else benc_write_str "length"; benc_write_int "$total_sz"; fi
            benc_write_str "meta version"; benc_write_int 2
            benc_write_str "name"; benc_write_str "$base_name"
            benc_write_str "piece length"; benc_write_int "$plen"
            local pcs_sz; pcs_sz=$(stat -c %s "$pieces_bin")
            benc_write_str "pieces"; printf '%d:' "$pcs_sz"; cat "$pieces_bin"
        else
            if (( is_dir )); then
                benc_write_str "files"; printf 'l'
                local i comp
                for (( i = 0; i < ${#src_files[@]}; i++ )); do
                    printf 'd'
                    benc_write_str "length"; benc_write_int "${src_sizes[i]}"
                    benc_write_str "path"; printf 'l'
                    local IFS='/'; for comp in ${src_rel[i]}; do benc_write_str "$comp"; done; unset IFS
                    printf 'ee'
                done
                printf 'e'
            else benc_write_str "length"; benc_write_int "$total_sz"; fi
            benc_write_str "name"; benc_write_str "$base_name"
            benc_write_str "piece length"; benc_write_int "$plen"
            local pcs_sz; pcs_sz=$(stat -c %s "$pieces_bin")
            benc_write_str "pieces"; printf '%d:' "$pcs_sz"; cat "$pieces_bin"
        fi
        printf 'e'

        if [[ "$CREATE_VER" == "v2" || "$CREATE_VER" == "hybrid" ]]; then
            benc_write_str "piece layers"; printf 'd'
            if (( ${#v2_layers[@]} > 0 )); then
                local -a sorted_roots=()
                mapfile -t sorted_roots < <(printf '%s\n' "${!v2_layers[@]}" | sort)
                local rk lh llen
                for rk in "${sorted_roots[@]}"; do
                    [[ -z "$rk" ]] && continue
                    lh="${v2_layers[$rk]}"; llen=$(( ${#lh} / 2 ))
                    printf '32:'; hex_to_bin "$rk"
                    printf '%d:' "$llen"; hex_to_bin "$lh"
                done
            fi
            printf 'e'
        fi

        if (( ${#WEBSEEDS[@]} > 0 )); then
            benc_write_str "url-list"; printf 'l'
            local ws
            for ws in "${WEBSEEDS[@]}"; do benc_write_str "$ws"; done
            printf 'e'
        fi

        printf 'e'
    } > "$CREATE_OUT"

    rm -rf "$tmp_dir"
    log_ok "Created $CREATE_VER torrent: $CREATE_OUT ($(format_bytes "$total_sz"))"
    return 0
}

# ==============================================================================
# CLI Argument Parsing & Entrypoint
# ==============================================================================

usage() {
    cat <<EOF
SHaring v$VERSION — Minimalist BitTorrent v1/v2/Hybrid Client (Pure Bash + Coreutils)

Usage:
  $0 [options] <torrent|magnet> [...]         Download 1 or multiple torrents (auto multi-mode)
  $0 --watch DIR [options]                    Watch folder for new .torrent/.magnet files
  $0 --info <file.torrent>                    Inspect torrent metadata
  $0 --scrape <file.torrent>                  Scrape trackers for seeders/leechers (BEP 48)
  $0 --verify [-d DIR] <file.torrent>         Verify files in parallel
  $0 --create <path> [options]                Create v1, v2 (BEP 52), or hybrid .torrent

Options:
  -d, --dir DIR            Output directory (default: .)
  -j, --jobs N             Parallel CPU threads (default: auto = $THREADS via nproc)
  -m, --max-peers N        Max concurrent peer workers (default: auto = $MAX_PEERS)
  -p, --port PORT          Reported client port (default: $LISTEN_PORT)
  --peer IP:PORT           Add a direct peer (IPv4 or [IPv6]:PORT, repeatable)
  --webseed URL            Add HTTP/HTTPS WebSeed URL (BEP 19, repeatable)
  --listen / --no-listen   Accept incoming TCP peers + MSE + DHT (default: on if socat)
  --upnp / --no-nat        UPnP IGD + NAT-PMP port forwarding (default: on)
  --utp                    Enable uTP (BEP 29) fallback over /dev/udp + \$EPOCHREALTIME
  --utp-only               Force uTP transport only (BEP 29)
  --proxy URL              Route TCP via socks5://host:port or http://host:port; disables UDP & listening
  --interface IFACE        Bind TCP to interface (socat); disables UDP & listening. DNS not covered
  --ipfilter FILE          Block IP ranges from eMule/qBit ipfilter.dat file
  --ban-threshold N        Auto-ban peer IP after N bad hashes (default: $BAN_THRESHOLD, 0=off)
  --no-resume              Disable fast-resume (.resume cache file)
  --lsd                    Enable Local Service Discovery (BEP 14, uses socat)
  --upnp                   Attempt UPnP IGD port forwarding (uses socat)
  --nat-pmp                Attempt NAT-PMP port forwarding (pure /dev/udp)
  --dht-node HOST:PORT     Use custom DHT bootstrap node (repeatable)
  --no-dht                 Disable DHT (BEP 5)
  --no-pex                 Disable PEX (BEP 11)
  --select SPEC            Selective files: indices (0,2 or 1-3) or globs (*.mkv)
  --priority SPEC          File priorities: e.g. "0:high,2:low,*.srt:high,*.nfo:skip"
  --first-last             Prioritize first & last pieces of each file (video preview)
  --temp-dir DIR           Download incomplete files into DIR, move to --dir on 100%
  --on-complete CMD        Run shell hook on completion (env: SHARING_NAME/HASH/DIR/SIZE)
  --encrypt [MODE]         MSE/PE: off | allow (default) | prefer | require | rc4
  -k, --insecure           Skip TLS certificate verification for HTTPS trackers/WebSeeds
  --max-dl KBPS            Limit download speed in KiB/s (0 = unlimited)
  --max-ul KBPS            Limit upload speed in KiB/s (0 = unlimited)
  --max-uploads N          Tit-for-Tat upload slots + optimistic unchoke (default: $MAX_UPLOADS, 0=unlimited)
  -s, --sequential         Sequential piece selection (default: Rarest-First + Endgame)
  --seed / --no-seed       Continue seeding after 100% (default: on) / exit immediately
  --seed-ratio RATIO       Stop seeding when upload ratio reaches RATIO (e.g. 2.0)
  --seed-time DUR          Stop seeding after duration (e.g. 60m, 2h, 1d)
  --super-seed             Enable Super-Seeding mode (BEP 16)
  --tui                    Interactive full-screen ANSI TUI (auto 256/16/mono & UTF-8/ASCII)
  --ascii                  Force pure ASCII TUI glyphs (for legacy terminals)
  --no-color               Disable ANSI colors (also honors NO_COLOR=1)
  --max-active N           Max concurrent downloads in multi-torrent queue (default: $MAX_ACTIVE)
  --watch DIR              Watch directory for new .torrent/.magnet files
  --session FILE           Persist & restore multi-torrent session state (jobs, pauses, limits)
  -q, --quiet              Suppress progress and info output
  -v, --verbose            Enable debug logging
  -V, --version            Show version and exit

Create mode options:
  --create PATH            Source file or directory
  --v1 | --v2 | --hybrid   Torrent format version (default: --v1)
  -o, --out FILE           Output .torrent path
  -t, --tracker URL        Tracker URL (repeatable)
  --webseed URL            Embed HTTP WebSeed (url-list, repeatable)
  --piece-kb KB            Piece size in KiB (default: $CREATE_PIECE_KB)
EOF
}

main() {
    (( $# == 0 )) && { usage; exit 1; }
    _need_arg() { (( $1 >= 2 )) || { log_err "Option '$2' requires an argument"; exit 1; }; }

    while (( $# > 0 )); do
        case "$1" in
            -h|--help)       usage; exit 0 ;;
            -d|--dir)        _need_arg $# "$1"; OUT_DIR="$2"; shift 2 ;;
            -j|--jobs)       _need_arg $# "$1"; THREADS="$2"; shift 2 ;;
            -m|--max-peers)  _need_arg $# "$1"; MAX_PEERS="$2"; shift 2 ;;
            -p|--port)       _need_arg $# "$1"; LISTEN_PORT="$2"; shift 2 ;;
            --peer)          _need_arg $# "$1"; MANUAL_PEERS+=("$2"); shift 2 ;;
            --webseed)       _need_arg $# "$1"; WEBSEEDS+=("$2"); shift 2 ;;
            --listen)        LISTEN_ENABLED=1; shift ;;
            --no-listen)     LISTEN_ENABLED=0; shift ;;
            --no-nat)        ENABLE_UPNP=0; ENABLE_NATPMP=0; shift ;;
            --utp)           ENABLE_UTP=1; shift ;;
            --utp-only)      ENABLE_UTP=1; UTP_ONLY=1; shift ;;
            --proxy)         _need_arg $# "$1"; PROXY_URL="$2"; shift 2 ;;
            --interface)     _need_arg $# "$1"; BIND_IFACE="$2"; shift 2 ;;
            --ipfilter)      _need_arg $# "$1"; IPFILTER_FILE="$2"; shift 2 ;;
            --ban-threshold) _need_arg $# "$1"; BAN_THRESHOLD="$2"; shift 2 ;;
            --no-resume)     ENABLE_RESUME=0; shift ;;
            --lsd)           ENABLE_LSD=1; shift ;;
            --upnp)          ENABLE_UPNP=1; shift ;;
            --nat-pmp)       ENABLE_NATPMP=1; shift ;;
            --scrape)        MODE="scrape"; shift ;;
            --_incoming)
                _need_arg $# "$1"
                MODE="_incoming"
                INCOMING_WORKDIR="$2"
                shift 2 ;;
            --_dht-handle)
                (( $# >= 4 )) || exit 1
                MODE="_dht_handle"
                DHT_HANDLE_WORKDIR="$2"; DHT_HANDLE_NODE_ID="$3"; DHT_HANDLE_INFO_HASH="$4"
                shift 4 ;;
            --dht-node)
                _need_arg $# "$1"
                if (( ! CUSTOM_DHT_ONLY )); then DHT_NODES=(); CUSTOM_DHT_ONLY=1; fi
                DHT_NODES+=("$2"); shift 2 ;;
            --no-dht)        ENABLE_DHT=0; shift ;;
            --no-pex)        ENABLE_PEX=0; shift ;;
            --select)        _need_arg $# "$1"; SELECT_FILTER="$2"; shift 2 ;;
            --priority)      _need_arg $# "$1"; PRIORITY_SPEC="$2"; shift 2 ;;
            --first-last)    FIRST_LAST=1; shift ;;
            --temp-dir)      _need_arg $# "$1"; TEMP_DIR="$2"; shift 2 ;;
            --on-complete)   _need_arg $# "$1"; ON_COMPLETE_CMD="$2"; shift 2 ;;
            --max-dl)        _need_arg $# "$1"; MAX_DL_KBS="$2"; shift 2 ;;
            --max-ul)        _need_arg $# "$1"; MAX_UL_KBS="$2"; shift 2 ;;
            --max-uploads)   _need_arg $# "$1"; MAX_UPLOADS="$2"; shift 2 ;;
            --encrypt)
                if (( $# >= 2 )) && [[ "$2" =~ ^(off|allow|prefer|require|rc4)$ ]]; then
                    ENCRYPT_MODE="$2"; shift 2
                else
                    ENCRYPT_MODE="prefer"; shift
                fi ;;
            -k|--insecure)   TLS_INSECURE=1; shift ;;
            -s|--sequential) SEQUENTIAL=1; shift ;;
            --seed)          SEED_AFTER=1; shift ;;
            --no-seed)       SEED_AFTER=0; shift ;;
            --seed-ratio)
                _need_arg $# "$1"
                SEED_RATIO_MILLE=$(parse_ratio_mille "$2") || { log_err "Invalid --seed-ratio: $2"; exit 1; }
                shift 2 ;;
            --seed-time)
                _need_arg $# "$1"
                SEED_TIME_SEC=$(parse_duration_sec "$2") || { log_err "Invalid --seed-time: $2"; exit 1; }
                shift 2 ;;
            --super-seed)    SUPER_SEED=1; SEED_AFTER=1; shift ;;
            --tui)           TUI_MODE=1; shift ;;
            --ascii)         TUI_FORCE_ASCII=1; shift ;;
            --no-color)      TUI_NO_COLOR=1; shift ;;
            --max-active)    _need_arg $# "$1"; MAX_ACTIVE="$2"; shift 2 ;;
            --watch)         _need_arg $# "$1"; WATCH_DIR="$2"; shift 2 ;;
            --session)       _need_arg $# "$1"; SESSION_FILE="$2"; shift 2 ;;
            --_job)          _need_arg $# "$1"; MODE="_job"; JOB_DIR="$2"; shift 2 ;;
            --_incoming-mux) _need_arg $# "$1"; MODE="_incoming_mux"; MUX_SESSION_DIR="$2"; shift 2 ;;
            -q|--quiet)      QUIET=1; shift ;;
            -v|--verbose)    VERBOSE=1; shift ;;
            -V|--version)    printf 'SHaring v%s (%s)\n' "$VERSION" "$CLIENT_PREFIX"; exit 0 ;;
            --info)          MODE="info"; shift ;;
            --verify)        MODE="verify"; shift ;;
            --create)        _need_arg $# "$1"; MODE="create"; CREATE_SRC="$2"; shift 2 ;;
            --v1)            CREATE_VER="v1"; shift ;;
            --v2)            CREATE_VER="v2"; shift ;;
            --hybrid)        CREATE_VER="hybrid"; shift ;;
            -o|--out)        _need_arg $# "$1"; CREATE_OUT="$2"; shift 2 ;;
            -t|--tracker)    _need_arg $# "$1"; CREATE_TRACKERS+=("$2"); shift 2 ;;
            --piece-kb)      _need_arg $# "$1"; CREATE_PIECE_KB="$2"; shift 2 ;;
            --)              shift; while (( $# > 0 )); do TORRENT_INPUTS+=("$1"); shift; done; break ;;
            -*)              log_err "Unknown option: $1"; usage; exit 1 ;;
            *)               TORRENT_INPUTS+=("$1"); TORRENT_INPUT="$1"; shift ;;
        esac
    done

    apply_privacy_mode

    case "$MODE" in
        info)          [[ -z "$TORRENT_INPUT" ]] && { log_err "Missing .torrent file"; exit 1; }; run_info ;;
        scrape)        [[ -z "$TORRENT_INPUT" ]] && { log_err "Missing .torrent file"; exit 1; }; run_scrape ;;
        verify)        [[ -z "$TORRENT_INPUT" ]] && { log_err "Missing .torrent file"; exit 1; }; run_verify ;;
        create)        run_create ;;
        download)
            if (( ${#TORRENT_INPUTS[@]} > 1 )) || [[ -n "$WATCH_DIR" || -n "$SESSION_FILE" ]]; then
                run_multi_session
            else
                [[ -z "$TORRENT_INPUT" ]] && { log_err "Missing .torrent file or magnet URI"; exit 1; }
                run_download
            fi ;;
        _job)          [[ -z "$TORRENT_INPUT" ]] && exit 1; run_download ;;
        _incoming)     run_incoming_peer ;;
        _incoming_mux) run_incoming_mux ;;
        _dht_handle)   run_dht_handle ;;
    esac
}

{ main "$@"; exit $?; }
