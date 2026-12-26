# SHaring

<div align="center">

# 🚨 100% VIBESLOPPED 🚨

### **REAL SOFTWARE ENGINEERS PLEASE DONT BEAT ME UP THIS IS JUST FUNNI SLOP AND NOTHING MORE**

> [!CAUTION]
> **DO NOT USE THIS WITH ANY EXPECTATIONS WHATSOEVER.**
> **IF THIS THING EVEN LAUNCHES, IT IS ALREADY A MIRACLE AND THE SECOND COMING.**
> It is a ~7,000-line BitTorrent client written in a single Bash script. It *somehow* pulls 5+ MiB/s on real torrents, has 768-bit Diffie-Hellman in pure Bash, a Vim/Emacs command palette, and a 4 FPS TUI — and it could explode at any moment. You have been warned.

</div>

---

## What is this abomination?

**SHaring v1.0.0** is a single-file, full-featured BitTorrent **v1 / v2 (BEP 52) / Hybrid** client written in **one `.sh` file** ([`sharing.sh`](sharing.sh)).

### Flex: Zero Heavy Dependencies
Runs out of the box on **pure `bash` (>= 4.3, `/dev/tcp`, `/dev/udp`) + GNU `coreutils` ONLY**.
- ❌ **NO** `python3`, `perl`, `node`, `C`, `Rust`, `Go`
- ❌ **NO** `curl`, `wget`, `nc`, `jq`, `bc`, `grep`, `sed`, `awk`, `find`
- ✅ **ONLY** `bash` + GNU `coreutils` (`dd`, `od`, `tr`, `sha1sum`, `sha256sum`, `nproc`, `mktemp`, `stat`, `truncate`, `timeout`, `date`, `sleep`, `wc`, `cut`, `sort`, `df`, `stty`)

### Optional Enhancements (auto-detected, graceful fallback if absent)
You don't need these to download/seed torrents, but if they are installed on your system, SHaring unlocks extra features automatically:

| Optional Tool | What it unlocks |
| :--- | :--- |
| **`openssl`** | **HTTPS trackers** (`https://...`) and **HTTPS WebSeeds** (BEP 19) |
| **`socat`** | **Incoming TCP connections** (`--listen` / passive seeding + MSE/PE Responder), **DHT UDP responder** (BEP 5), **LSD** LAN discovery (BEP 14), **UPnP IGD** SSDP port mapping, **SOCKS5 / HTTP proxy** (`--proxy`), and **VPN kill-switch interface binding** (`--interface`) |

---

## Features (somehow, all in one `.sh` file)

- **Protocols**:
  - **BitTorrent v1 (BEP 3)**, **BitTorrent v2 (BEP 52)** (SHA-256 Merkle trees, active `HASH_REQUEST`/`HASHES` client & server, `--create --v2`), and **Hybrid v1+v2** (with BEP 47 virtual `.pad` files)
  - **Magnet links (BEP 9)** (`btih` hex/base32 & `btmh` v2) + `ut_metadata`
  - **BEP 5 / BEP 32 DHT** (IPv4 + IPv6 Kademlia `get_peers` + `announce_peer` over `/dev/udp` + persistent node cache)
  - **BEP 6 Fast Extension**, **BEP 10 Extension Protocol**, **BEP 11 PEX**, **BEP 12 Multitracker**, **BEP 14 LSD**, **BEP 15 UDP Trackers**, **BEP 16 Super-Seeding**, **BEP 19 HTTP/HTTPS WebSeeds**, **BEP 23/7 IPv4 & IPv6 compact peers**, **BEP 48 Tracker Scrape**
  - **BEP 29 uTP** basic bridge over `/dev/udp` + `$EPOCHREALTIME` (ACK retransmission, out-of-order reorder buffer, LEDBAT pacing)
  - **MSE/PE Encryption**: 100% pure-Bash 768-bit Montgomery Diffie-Hellman + RC4 (Initiator & Responder; default `--encrypt allow`)
- **Engine**:
  - Block-level multi-peer shared pieces in `/dev/shm` + adaptive pipeline depth (`4..96`)
  - Rarest-First, Sequential (`-s`), **File Priorities** (`--priority`), **First & Last piece first** (`--first-last`), Endgame Mode with `CANCEL`
  - **Tit-for-Tat + Optimistic Unchoke** (`--max-uploads`), auto-seeding by default with **`--seed-ratio`** and **`--seed-time`** limits
  - **Fast-Resume** (`.resume` cache, 0 re-hashing on restart), **Smart Ban** for corrupt shared pieces, `ipfilter.dat` support
  - **Incomplete → Complete** (`--temp-dir`), **`--on-complete`** shell hook, pre-start disk space check (`df`)
  - **Multi-Torrent Session Manager** with `--watch` folder, `--max-active` queue, shared `--listen` multiplexer, and **`--session`** persistence
- **Interactive TUI (`--tui`)**:
  - 4 FPS full-screen ANSI TUI with automatic terminal fallbacks (`256-color` / `16-color` / `mono` / `NO_COLOR` / `UTF-8` / `--ascii` / `dumb` CLI fallback)
  - **Vim (`:`) & Emacs (`Alt-x` / `M-x`) command palette** with Tab-completion, history, and scrollable `:help [topic]`
  - **Layout-independent hotkeys** via Kitty Keyboard Protocol (`CSI > 4 u`) + Cyrillic fallback

---

## Usage

```bash
chmod +x sharing.sh

# Download with interactive TUI (auto-seeds after 100%)
./sharing.sh --tui "file.torrent"

# Magnet link with port forwarding and download limit
./sharing.sh --tui -p 43824 --max-dl 5000 "magnet:?xt=urn:btih:..."

# Preview video while downloading + move to final dir + notify when done
./sharing.sh --tui --first-last --temp-dir /tmp/inc -d ~/Videos \
  --on-complete 'notify-send "Done" "$SHARING_NAME"' "movie.torrent"

# Stop seeding after ratio 2.0 or 60 minutes (or exit immediately with --no-seed)
./sharing.sh --tui --seed-ratio 2.0 --seed-time 60m "file.torrent"
./sharing.sh --no-seed "file.torrent"

# Multi-torrent session with persistence & watch folder
./sharing.sh --tui --session ~/.sharing.session --watch ~/torrents/

# Inspect, verify, scrape, or create v1/v2/hybrid torrents
./sharing.sh --info "file.torrent"
./sharing.sh --verify -d ~/Downloads "file.torrent"
./sharing.sh --scrape "file.torrent"
./sharing.sh --create ./my_folder --hybrid -t http://tracker.example/announce -o my.torrent
```

### TUI Hotkeys & Command Palette
- `1` / `2` / `3` / `Tab` — Peers / Files / Logs
- `p` / `Space` — Pause / Resume
- `s` — Toggle Sequential / Rarest-First
- `+` / `-` — Adjust download speed limit
- `a` — Manual tracker re-announce
- `:` or `Alt-x` — Open command palette (`:max-dl`, `:max-ul`, `:seed-ratio`, `:seed-time`, `:priority`, `:first-last`, `:select`, `:peer`, `:ban`, `:kick`, `:encrypt`, `:ascii`, `:color`, `:save`, `:verify`, etc.)
- `?` or `:help [topic]` — Scrollable help screen
- `q` — Save `.resume` & quit

---

## License

Licensed under the **GNU General Public License v3.0 (GPL-3.0)** — see the [`LICENSE`](LICENSE) file for details.
