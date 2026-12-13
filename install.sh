#!/bin/bash
# AmneziaWG server installer (userspace amneziawg-go) for Debian/Ubuntu.
# Run as root on a fresh server. See README.md.
#
# Usage: install.sh [options]   (install.sh --help prints the same list)
set -euo pipefail

# Only die() is needed before the kit checkout is known (--help, bootstrap through `curl | bash`);
# lib/common.sh is sourced below, once HERE is known, and defines it again together with the rest.
die() { echo "error: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
AmneziaWG server installer (userspace amneziawg-go) for Debian/Ubuntu.
Run as root on a fresh server. See README.md.

  --subnet 10.79.0      tunnel /24 prefix (server gets .1)        default: 10.77.0
  --port 443            UDP listen port                           default: 443
  --endpoint IP|HOST    public address written into client files  default: auto-detected
  --wan-if eth0         outgoing interface for NAT                default: from default route
  --bin-dir DIR         use prebuilt amneziawg-go, awg, awg-quick from DIR (skip build)
  --build-only DIR      only build the three binaries into DIR and exit
  --first-client NAME   create a client right after install       default: none
  --protocol 1.0|1.5|2.0|3.1  AmneziaWG protocol version              default: 1.0 (menu 1/2/3/4 in a terminal)
  --no-service          write files only: no systemd, sysctl, firewall (for testing)
  --block-ping          also drop incoming ping on the uplink (runs block-ping on; see README)
  --block-ru            refuse Russian addresses for all clients (runs awg-client block-ru on; see README)
  --allow-outdated      do not stop if this git checkout is behind upstream
  --upstream-head       build the newest amneziawg-go/-tools instead of the reviewed
                        commits in upstream.lock (unreviewed code, runs as root)
EOF
}

need_value() {  # need_value "$@" within an option branch
  [ $# -ge 2 ] || die "$1 requires a value"
  case "$2" in
    --*) die "$1 requires a value" ;;
  esac
}

valid_subnet() {
  local re='^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$' a b c
  [[ "$1" =~ $re ]] || return 1
  for a in "${BASH_REMATCH[@]:1}"; do
    # leading zeros may be rejected by the kernel/nftables: require canonical octets
    [ "$a" = 0 ] || [[ "$a" != 0* ]] || return 1
  done
  a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]})); c=$((10#${BASH_REMATCH[3]}))
  [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ]
}

ip2int() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }

subnet_conflicts() {  # subnet_conflicts <a.b.c>: "error|warn <route>" per IPv4 route overlapping <a.b.c>.0/24
  local net dst len rnet mask line kind
  net=$(ip2int "$1.0")
  while IFS= read -r line; do
    dst=${line%% *}
    [[ "$dst" =~ ^[0-9]+(\.[0-9]+){3}(/[0-9]+)?$ ]] || continue   # skips default, unreachable, ...
    len=32; [[ "$dst" != */* ]] || len=${dst#*/}
    rnet=$(ip2int "${dst%/*}")
    # two prefixes overlap when they agree on the shorter one's bits
    mask=$(( len < 24 ? len : 24 )); mask=$(( mask == 0 ? 0 : (0xffffffff << (32 - mask)) & 0xffffffff ))
    [ $(( net & mask )) = $(( rnet & mask )) ] || continue
    # inside our /24, or a directly connected network: the tunnel would cut the server off
    # from those hosts. A broader routed prefix (e.g. a 10.0.0.0/8 VPC route) only loses this /24.
    kind=warn
    if [ "$len" -ge 24 ] || [[ " $line " == *" scope link "* ]]; then kind=error; fi
    echo "$kind $line"
  done < <(ip -4 route show 2>/dev/null)
}

SUBNET=10.77.0; PORT=443; ENDPOINT=; WAN_IF=; BIN_DIR=; BUILD_ONLY=; FIRST=; PROTOCOL=; NO_SERVICE=0; ALLOW_OUTDATED=0; BLOCK_PING=0; BLOCK_RU=0; UPSTREAM_HEAD=0
ORIG_ARGS=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --subnet) need_value "$@"; SUBNET=$2; shift 2 ;;
    --port) need_value "$@"; PORT=$2; shift 2 ;;
    --endpoint) need_value "$@"; ENDPOINT=$2; shift 2 ;;
    --wan-if) need_value "$@"; WAN_IF=$2; shift 2 ;;
    --bin-dir) need_value "$@"; BIN_DIR=$2; shift 2 ;;
    --build-only) need_value "$@"; BUILD_ONLY=$2; shift 2 ;;
    --first-client) need_value "$@"; FIRST=$2; shift 2 ;;
    --protocol) need_value "$@"; PROTOCOL=$2; shift 2 ;;
    --no-service) NO_SERVICE=1; shift ;;
    --block-ping) BLOCK_PING=1; shift ;;
    --block-ru) BLOCK_RU=1; shift ;;
    --allow-outdated) ALLOW_OUTDATED=1; shift ;;
    --upstream-head) UPSTREAM_HEAD=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ "$PORT" =~ ^[0-9]{1,5}$ ]] || die "--port must be a number (1-65535)"
PORT=$((10#$PORT))
{ [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ]; } || die "--port must be 1-65535"
valid_subnet "$SUBNET" || die "--subnet must look like 10.79.0 (each part 0-255, no leading zeros)"
[ -z "$PROTOCOL" ] || case "$PROTOCOL" in 1.0|1.5|2.0|3.1) ;; *) die "--protocol must be 1.0, 1.5, 2.0 or 3.1" ;; esac

# Started through `curl ... | bash` or with a lone script file: no kit checkout next to this
# script, so fetch the kit into /opt/awg-vps-kit (or fast-forward the clone there) and continue
# from it. BASH_SOURCE tells a piped run apart from a run in a folder that merely contains
# an unrelated awg-client.
SELF=${BASH_SOURCE[0]:-}
SELF_DIR=
[ -z "$SELF" ] || SELF_DIR=$(cd "$(dirname "$SELF")" && pwd)
if [ -z "$SELF_DIR" ] || [ ! -f "$SELF_DIR/awg-client" ]; then
  KIT=/opt/awg-vps-kit
  cd /   # the current folder does not matter (it may even have been deleted)
  [ "$(id -u)" = 0 ] || die "run as root"
  command -v git >/dev/null || { apt-get update -qq && apt-get install -y -qq git ca-certificates >/dev/null; }
  if [ -d "$KIT/.git" ]; then
    git -C "$KIT" pull --ff-only -q || die "cannot fast-forward $KIT (local changes?)"
  elif [ -e "$KIT" ]; then
    die "$KIT exists but is not a clone of the kit; move it away and run this again"
  else
    git clone -q https://github.com/thejohnd0e/awg-vps-kit.git "$KIT"
  fi
  exec "$KIT/install.sh" "${ORIG_ARGS[@]}"
fi

HERE=$SELF_DIR
DIR=/etc/amnezia/amneziawg
IF=awg0
LIB_DIR=/usr/local/lib/awg-vps-kit

# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

[ "$(id -u)" = 0 ] || die "run as root"

# take_lock comes from lib/common.sh.
# --build-only writes nothing outside its output directory and is called by update.sh,
# which already holds the lock: taking it there would deadlock. The lock is taken below,
# after the protocol prompt, just before the first check of installed state.

# Protocol version: asked first, before the slow steps; silently 1.0 without a terminal.
if [ -z "$PROTOCOL" ] && [ -z "$BUILD_ONLY" ] && ( : < /dev/tty ) 2>/dev/null; then
  {
    echo "AmneziaWG protocol version:"
    echo "  1 - version 1.0  classic: Jc/Jmin/Jmax, S1/S2, H1-H4 (works with every client)"
    echo "  2 - version 1.5  adds I1 signature packet (QUIC-like), client side; needs a client with 1.5 support"
    echo "  3 - version 2.0  adds S3/S4 and H1-H4 as ranges; needs a client with 2.0 support"
    echo "  4 - version 3.1  header protection, equal S, RandomTrailers; needs a client with 3.1 support (Amnezia VPN >= 5.0.1.5)"
    printf 'Choose 1-4 [1]: '
  } > /dev/tty
  read -r PROTOCOL < /dev/tty || PROTOCOL=
  case "$PROTOCOL" in 1) PROTOCOL=1.0 ;; 2) PROTOCOL=1.5 ;; 3) PROTOCOL=2.0 ;; 4) PROTOCOL=3.1 ;; esac
fi
PROTOCOL=${PROTOCOL:-1.0}
case "$PROTOCOL" in 1.0|1.5|2.0|3.1) ;; *) die "--protocol must be 1.0, 1.5, 2.0 or 3.1" ;; esac
command -v apt-get >/dev/null || die "only Debian/Ubuntu (apt) is supported"
export DEBIAN_FRONTEND=noninteractive

# Fail early, before the (slow) build: an existing install and a busy UDP port.
if [ -z "$BUILD_ONLY" ]; then
  take_lock
  if [ -f "$DIR/$IF.conf" ]; then die "$DIR/$IF.conf already exists, refusing to overwrite (remove it first if this is intended)"; fi
  if command -v ip >/dev/null; then
    conflicts=$(subnet_conflicts "$SUBNET")
    if grep -q '^error ' <<<"$conflicts"; then
      die "tunnel subnet $SUBNET.0/24 overlaps a network this server already uses:
$(sed -n 's/^error /  /p' <<<"$conflicts")
pick another one with --subnet (for example 10.79.0)"
    fi
    [ -z "$conflicts" ] || echo "warning: tunnel subnet $SUBNET.0/24 is inside an existing route; that part of it will go to the tunnel:
$(sed -n 's/^warn /  /p' <<<"$conflicts")" >&2
  fi
  if [ "$NO_SERVICE" = 0 ] && command -v ss >/dev/null; then
    busy=$(ss -H -ulnp "sport = :$PORT" 2>/dev/null || true)
    [ -z "$busy" ] || die "UDP port $PORT is already in use:
$busy
stop that service or pick another port with --port"
  fi
fi

# Warn if this checkout is behind its upstream: the installer installs what is here.
if [ -z "$BUILD_ONLY" ] && [ "$ALLOW_OUTDATED" = 0 ] && command -v git >/dev/null && [ -d "$HERE/.git" ] \
   && git -C "$HERE" rev-parse -q --verify '@{u}' >/dev/null 2>&1 \
   && timeout 15 git -C "$HERE" fetch -q 2>/dev/null; then
  behind=$(git -C "$HERE" rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0)
  [ "$behind" = 0 ] || die "this checkout is $behind commit(s) behind upstream; run: git -C $HERE pull   (or pass --allow-outdated)"
fi

# ---------------------------------------------------------------- build
# The reviewed upstream commit of a component, from the lock file shipped with the kit.
pinned_commit() {  # pinned_commit <amneziawg-go|amneziawg-tools>: 40-hex commit or nothing
  awk -F= -v k="$1" '$1 == k && length($2) == 40 && $2 ~ /^[0-9a-f]+$/ { print $2; exit }' "$HERE/upstream.lock" 2>/dev/null || true
}
fetch_upstream() {  # fetch_upstream <name> <url> <dir>: the pinned commit checked out in <dir> (HEAD with --upstream-head)
  local name=$1 url=$2 dir=$3 want
  if [ "$UPSTREAM_HEAD" = 1 ]; then
    git clone -q --depth 1 "$url" "$dir" || die "cannot clone $url"
    return 0
  fi
  want=$(pinned_commit "$name")
  [ -n "$want" ] || die "no valid $name commit in $HERE/upstream.lock (restore the file, or pass --upstream-head)"
  git init -q "$dir"
  # GitHub serves any commit by its id; a full clone is the fallback for servers that do not
  if ! { git -C "$dir" fetch -q --depth 1 "$url" "$want" && git -C "$dir" checkout -q FETCH_HEAD; } 2>/dev/null; then
    rm -rf "$dir"
    if ! { git clone -q "$url" "$dir" && git -C "$dir" checkout -q "$want"; }; then
      die "cannot fetch $name commit $want from $url"
    fi
  fi
  [ "$(git -C "$dir" rev-parse HEAD)" = "$want" ] || die "$name: checked out the wrong commit (wanted $want)"
}

build_binaries() (  # build_binaries <outdir>; subshell so cleanup covers every exit path
  set -euo pipefail
  local out=$1 src go_bin need have arch json file sha how
  mkdir -p "$out"
  log "Installing build dependencies"
  apt-get update -qq
  apt-get install -y -qq git make gcc curl ca-certificates

  src=$(mktemp -d /var/tmp/awg-build.XXXXXX)
  trap 'rm -rf "$src"' EXIT
  fetch_upstream amneziawg-go https://github.com/amnezia-vpn/amneziawg-go "$src/awg-go"
  fetch_upstream amneziawg-tools https://github.com/amnezia-vpn/amneziawg-tools "$src/awg-tools"
  how="pinned in upstream.lock"; [ "$UPSTREAM_HEAD" = 0 ] || how="upstream HEAD, not reviewed"
  echo "amneziawg-go:    $(git -C "$src/awg-go" log -1 --format='%h %ad' --date=short) ($how)"
  echo "amneziawg-tools: $(git -C "$src/awg-tools" log -1 --format='%h %ad' --date=short) ($how)"

  # Go: distro package if it is new enough, otherwise the official tarball.
  need=$(awk '$1=="go"{print $2; exit}' "$src/awg-go/go.mod")
  have=
  if ! command -v go >/dev/null; then
    log "Installing golang-go from apt (can take a minute)"
    apt-get install -y -qq golang-go >/dev/null 2>&1 || true
  fi
  if command -v go >/dev/null; then have=$(go env GOVERSION | sed 's/^go//'); fi
  if [ -z "$have" ] || [ "$(printf '%s\n%s\n' "$need" "$have" | sort -V | head -1)" != "$need" ]; then
    log "Go $need or newer is needed (have: ${have:-none}), downloading the official toolchain"
    case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) die "unsupported CPU $(uname -m)" ;; esac
    json=$(curl -fsSL 'https://go.dev/dl/?mode=json') || die "cannot download the Go release list from go.dev"
    file=$(printf '%s\n' "$json" | grep -o "\"filename\": \"go[0-9.]*\.linux-$arch\.tar\.gz\"" | head -1 | cut -d'"' -f4)
    [ -n "$file" ] || die "cannot find a Go tarball for $arch"
    sha=$(printf '%s\n' "$json" | grep -A8 "\"filename\": \"$file\"" | grep '"sha256"' | head -1 | cut -d'"' -f4)
    curl -fL -# "https://go.dev/dl/$file" -o "$src/go.tgz" || die "cannot download $file"
    [ "$(sha256sum "$src/go.tgz" | cut -d' ' -f1)" = "$sha" ] || die "Go tarball checksum mismatch"
    tar -C "$src" -xzf "$src/go.tgz"          # extracts to $src/go
    go_bin=$src/go/bin/go
  else
    go_bin=$(command -v go)
  fi
  echo "go: $("$go_bin" version)"

  log "Building amneziawg-go (low-memory settings, can take a few minutes, no output until done)"
  ( cd "$src/awg-go" && GOFLAGS=-p=1 GOGC=50 "$go_bin" build -trimpath -ldflags="-s -w" -o "$out/amneziawg-go" . )
  log "Building awg and awg-quick"
  ( cd "$src/awg-tools/src" && make -j1 >/dev/null )
  cp "$src/awg-tools/src/wg" "$out/awg"
  cp "$src/awg-tools/src/wg-quick/linux.bash" "$out/awg-quick"
  chmod 755 "$out/amneziawg-go" "$out/awg" "$out/awg-quick"
  {
    echo "amneziawg-go=$(git -C "$src/awg-go" rev-parse HEAD)"
    echo "amneziawg-tools=$(git -C "$src/awg-tools" rev-parse HEAD)"
  } > "$out/versions"
)

if [ -n "$BUILD_ONLY" ]; then
  build_binaries "$BUILD_ONLY"
  ls -la "$BUILD_ONLY"
  exit 0
fi

# ------------------------------------------------------------- binaries
if [ -z "$BIN_DIR" ]; then
  BIN_DIR=/opt/amneziawg/bin
  build_binaries "$BIN_DIR"
fi
for f in amneziawg-go awg awg-quick; do [ -x "$BIN_DIR/$f" ] || die "missing $BIN_DIR/$f"; done
# 3.1 relies on the reviewed engine: with --bin-dir the binary is unverified, so warn (never
# refuse) when its versions file is missing or pins a different amneziawg-go than upstream.lock.
if [ "$PROTOCOL" = 3.1 ] && { [ ! -f "$BIN_DIR/versions" ] || [ "$(kv "$BIN_DIR/versions" amneziawg-go)" != "$(pinned_commit amneziawg-go)" ]; }; then
  echo "warning: $BIN_DIR amneziawg-go is not the reviewed 3.1 build (no versions file, or a different amneziawg-go than upstream.lock); protocol 3.1 may not work" >&2
fi
log "Installing binaries to /usr/local/bin"
apt-get install -y -qq iproute2 nftables qrencode curl >/dev/null
install -m 755 "$BIN_DIR/amneziawg-go" "$BIN_DIR/awg" "$BIN_DIR/awg-quick" /usr/local/bin/
# the library first: awg-client sources it from here
install -d -m 755 "$LIB_DIR"
install -m 644 "$HERE/lib/common.sh" "$LIB_DIR/common.sh"
install -m 644 "$HERE/geodata/ru-ipv4.txt" "$LIB_DIR/ru-ipv4.txt"   # used by awg-client block-ru
install -m 755 "$HERE/awg-client" /usr/local/bin/awg-client
install -m 755 "$HERE/block-ping" /usr/local/bin/block-ping

# -------------------------------------------------------- network facts
[ -n "$WAN_IF" ] || WAN_IF=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
[ -n "$WAN_IF" ] || die "cannot detect the outgoing interface, pass --wan-if"
if [ -z "$ENDPOINT" ]; then
  # several services: one of them may be down or blocked; accept only a bare IPv4 address
  for url in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    got=$(curl -4 -fsS --max-time 10 "$url" 2>/dev/null | tr -d ' \r\n' || true)
    if [[ "$got" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then ENDPOINT=$got; break; fi
  done
  [ -n "$ENDPOINT" ] || die "cannot detect the public IP (api.ipify.org, ifconfig.me and icanhazip.com failed), pass --endpoint"
fi

# ----------------------------------------------------------- parameters
# H1-H4: four distinct values, or (2.0) four non-overlapping ranges; same generator as awg-client
mapfile -t H < <(awg_h_values "$PROTOCOL")
[ ${#H[@]} -eq 4 ] || die "could not generate the H1-H4 values"
if [ "$PROTOCOL" = 3.1 ]; then
  S1=$(awg_s31_value); S2=$S1   # 3.1: all four S are one equal value (15-32); S1+56 != S2 holds
else
  S1=$(shuf -i 15-150 -n 1); S2=$(shuf -i 15-150 -n 1)
  while [ $((S1 + 56)) -eq "$S2" ]; do S2=$(shuf -i 15-150 -n 1); done
fi

# From here on the run creates installed state. If it fails before the tunnel is up, undo
# what blocks a re-run (the service, NAT, ufw rules) and move the files aside, so the next
# install.sh starts clean while the failed attempt stays available for diagnosis.
INSTALL_OK=0; DIR_EXISTED=0; UFW_PORT_ADDED=0; UFW_ROUTE_ADDED=0; UNIT_ENABLED=0
[ ! -e "$DIR" ] || DIR_EXISTED=1
cleanup_failed_install() {
  local rc=$? ts
  [ "$INSTALL_OK" = 0 ] || return 0
  trap - EXIT
  ts=$(date +%Y%m%d-%H%M%S)
  echo "install failed: undoing this attempt" >&2
  if [ "$UNIT_ENABLED" = 1 ]; then systemctl disable --now "awg-quick@$IF" >/dev/null 2>&1 || true; fi
  nft delete table ip awg_nat 2>/dev/null || true
  [ "$UFW_PORT_ADDED" = 0 ] || ufw delete allow "$PORT/udp" >/dev/null 2>&1 || true
  [ "$UFW_ROUTE_ADDED" = 0 ] || ufw route delete allow in on "$IF" out on "$WAN_IF" >/dev/null 2>&1 || true
  if [ "$DIR_EXISTED" = 0 ] && [ -d "$DIR" ]; then
    mv "$DIR" "$DIR.failed-$ts" && echo "files of the failed attempt: $DIR.failed-$ts (remove it when done)" >&2
  elif [ -f "$DIR/$IF.conf" ]; then
    # the folder was there before (e.g. uninstall --keep-config): only move what this run wrote
    mv "$DIR/$IF.conf" "$DIR/$IF.conf.failed-$ts" && echo "config of the failed attempt: $DIR/$IF.conf.failed-$ts" >&2
  fi
  exit "$rc"
}
trap cleanup_failed_install EXIT
trap 'exit 130' INT TERM

mkdir -p "$DIR/clients" "$DIR/transactions"
chmod 700 "$DIR" "$DIR/clients" "$DIR/transactions"
( umask 077
  awg genkey > "$DIR/srv.key"
  awg pubkey < "$DIR/srv.key" > "$DIR/srv.pub"
)
chmod 600 "$DIR/srv.key"; chmod 644 "$DIR/srv.pub"
[ ! -f "$BIN_DIR/versions" ] || install -m 644 "$BIN_DIR/versions" "$DIR/versions"
{
  echo "version=$(tr -d '\r\n ' < "$HERE/VERSION" 2>/dev/null || echo unknown)"
  echo "commit=$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo unknown)"
} > "$DIR/kit-version"; chmod 644 "$DIR/kit-version"
echo "$ENDPOINT" > "$DIR/endpoint"; chmod 644 "$DIR/endpoint"
{
  echo "protocol=$PROTOCOL"
  # 1.5: QUIC-like Initial header, random connection id, then random payload (client side only)
  [ "$PROTOCOL" != 1.5 ] || echo "I1=$AWG_I1_DEFAULT"
  # 3.1: client-side sender fields and timer ranges (see awg-client extra_fields)
  [ "$PROTOCOL" != 3.1 ] || awg_31_client_defaults
} > "$DIR/protocol"; chmod 644 "$DIR/protocol"

# -------------------------------------------------------------- firewall
# NAT through nftables (own table, removed on stop).
cat > "$DIR/nat-up.nft" <<EOF
table ip awg_nat
delete table ip awg_nat
table ip awg_nat {
  chain post {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr $SUBNET.0/24 oifname "$WAN_IF" masquerade
  }
  chain awg_forward {
    type filter hook forward priority filter - 1; policy accept;
    # NO MSS clamping here, on purpose: a clamp to the 1280 MTU of the server interface makes every
    # site see "MTU 1280" and flag the connection as a VPN (see DECISIONS.md, hard rule).
    iifname "$IF" accept
    oifname "$IF" ct state established,related accept
  }
}
EOF
chmod 644 "$DIR/nat-up.nft"

# 3.1 header-protection key: a secret, written only into awg0.conf (mode 600) below.
HPK=
if [ "$PROTOCOL" = 3.1 ]; then
  HPK=$(awg genkey)
  [ -n "$HPK" ] || die "awg genkey failed; cannot generate the HeaderProtectionKey"
fi

cat > "$DIR/$IF.conf" <<EOF
[Interface]
PrivateKey = $(cat "$DIR/srv.key")
Address = $SUBNET.1/24
ListenPort = $PORT
MTU = 1280
Jc = 5
Jmin = 40
Jmax = 900
S1 = $S1
S2 = $S2
H1 = ${H[0]}
H2 = ${H[1]}
H3 = ${H[2]}
H4 = ${H[3]}
PostUp = nft -f $DIR/nat-up.nft
PostDown = nft delete table ip awg_nat 2>/dev/null || true
EOF
chmod 600 "$DIR/$IF.conf"
[ "$PROTOCOL" != 2.0 ] || awg_s34_values >> "$DIR/$IF.conf"
[ "$PROTOCOL" != 3.1 ] || printf 'S3 = %s\nS4 = %s\nHeaderProtectionKey = %s\nRandomTrailers = on\nContentPaddingAddition = 10-100\n' "$S1" "$S1" "$HPK" >> "$DIR/$IF.conf"
install -m 644 "$HERE/README.md" "$DIR/README.md"
install -m 644 "$HERE/upstream.lock" "$DIR/upstream.lock"

# firewalld is not supported (see README): say so instead of leaving a tunnel that looks
# installed but is blocked by its default zone.
if command -v firewall-cmd >/dev/null 2>&1 && [ "$(firewall-cmd --state 2>/dev/null || true)" = running ]; then
  echo "warning: firewalld is running but not supported by this kit; open UDP $PORT and allow forwarding from $IF yourself, or use ufw (see README)" >&2
fi

if [ "$NO_SERVICE" = 1 ]; then
  INSTALL_OK=1
  log "Files written (--no-service): $DIR"
  [ -z "$FIRST" ] || echo "warning: --first-client is ignored with --no-service" >&2
else
  log "Enabling IP forwarding"
  printf '%s\n' 'net.ipv4.ip_forward=1' > /etc/sysctl.d/99-awg.conf
  chmod 644 /etc/sysctl.d/99-awg.conf
  sysctl -q -p /etc/sysctl.d/99-awg.conf

  # ufw (if active) also needs the UDP port and a forwarding rule; its own FORWARD
  # policy is DROP and would block the tunnel even though the nft table accepts it.
  # LC_ALL=C: the status line is localised otherwise.
  if command -v ufw >/dev/null && LC_ALL=C ufw status | grep -q '^Status: active'; then
    log "ufw is active: allowing $PORT/udp and routing $IF -> $WAN_IF"
    # remember which rules are new: a failed install removes only those, never the admin's own
    ufw_had=$(LC_ALL=C ufw show added 2>/dev/null || true)
    grep -qxF "ufw allow $PORT/udp" <<<"$ufw_had" || UFW_PORT_ADDED=1
    grep -qxF "ufw route allow in on $IF out on $WAN_IF" <<<"$ufw_had" || UFW_ROUTE_ADDED=1
    ufw allow "$PORT/udp" >/dev/null
    ufw route allow in on "$IF" out on "$WAN_IF" >/dev/null
  fi

  log "Creating systemd service awg-quick@$IF"
  # the unit lives in the kit so update.sh can refresh it on existing servers
  install -m 644 "$HERE/awg-quick@.service" /etc/systemd/system/awg-quick@.service
  systemctl daemon-reload
  UNIT_ENABLED=1
  systemctl enable "awg-quick@$IF"
  systemctl start "awg-quick@$IF" || true
  sleep 2
  systemctl is-active "awg-quick@$IF" >/dev/null || { journalctl -u "awg-quick@$IF" -n 30 --no-pager; die "service did not start"; }
  awg show "$IF" | sed -n '1,5p'

  # The unit is oneshot: if amneziawg-go dies, systemd still reports "active" and the
  # tunnel is gone. The timer restarts it within ~30 s (and skips while a kit operation
  # holds the lock).
  log "Enabling the watchdog timer (awg-watchdog.timer)"
  install -m 755 "$HERE/awg-watchdog" /usr/local/bin/awg-watchdog
  install -m 644 "$HERE/awg-watchdog.service" "$HERE/awg-watchdog.timer" /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable --now awg-watchdog.timer >/dev/null
  INSTALL_OK=1

  cat <<EOF

AmneziaWG server is ready.
  Address:  $ENDPOINT:$PORT/udp   tunnel $SUBNET.0/24   protocol $PROTOCOL   NAT via $WAN_IF
  Config:   $DIR/$IF.conf
  Help:     awg-client help      (full notes: $DIR/README.md)
If the provider has an external firewall / security group, open UDP $PORT there.
EOF
fi

if [ "$BLOCK_PING" = 1 ] && [ "$NO_SERVICE" = 0 ]; then
  log "Blocking incoming ping on the uplink"
  block-ping on --wan-if "$WAN_IF"
fi

exec 9>&-   # release the kit lock: awg-client takes it itself
if [ "$BLOCK_RU" = 1 ]; then
  if [ "$NO_SERVICE" = 0 ]; then
    log "Refusing Russian addresses for all clients"
    awg-client block-ru on
  else
    echo "warning: --block-ru is ignored with --no-service" >&2
  fi
fi

if [ -n "$FIRST" ] && [ "$NO_SERVICE" = 0 ]; then
  log "Creating first client: $FIRST"
  awg-client add "$FIRST"
fi
