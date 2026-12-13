#!/bin/bash
# Maintainer tool (not installed on servers): refresh geodata/ru-ipv4.txt, the Russian IPv4
# networks used by `awg-client block-ru`. Takes the RU entry of a v2fly/geoip release, checks
# the download against the SHA-256 digest GitHub publishes for it, and writes one network per line.
# Review the diff and run the test suites before committing.
#
# Usage: tools/update-geodata.sh [RELEASE_TAG]     (default: the newest release)
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TAG=${1:-latest}
for t in curl jq python3 sha256sum; do command -v "$t" >/dev/null || die "$t is required"; done
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

api=https://api.github.com/repos/v2fly/geoip/releases
if [ "$TAG" = latest ]; then api=$api/latest; else api=$api/tags/$TAG; fi
curl -fsSL --retry 3 -m 60 -o "$tmp/release.json" "$api"
TAG=$(jq -r .tag_name "$tmp/release.json")
url=$(jq -r '.assets[] | select(.name == "geoip.dat") | .browser_download_url' "$tmp/release.json")
sha=$(jq -r '.assets[] | select(.name == "geoip.dat") | .digest // "" | ltrimstr("sha256:")' "$tmp/release.json")
[[ -n "$url" && "$sha" =~ ^[0-9a-f]{64}$ ]] || die "release $TAG has no geoip.dat with a SHA-256 digest"
curl -fsSL --retry 3 -m 300 -o "$tmp/geoip.dat" "$url"
[ "$(sha256sum "$tmp/geoip.dat" | cut -d' ' -f1)" = "$sha" ] || die "sha256 mismatch for $url"

mkdir -p "$ROOT/geodata"
python3 -I - "$tmp/geoip.dat" "$TAG" "$sha" > "$tmp/ru-ipv4.txt" <<'EOF'
import ipaddress, sys

# Qrator (DDoS protection in front of many Russian sites): the upstream list places it elsewhere.
EXTRA = ["178.248.232.0/21"]

def varint(data, pos):
    value = shift = 0
    while True:
        byte = data[pos]
        pos += 1
        value |= (byte & 127) << shift
        shift += 7
        if byte < 128:
            return value, pos

def fields(data):
    pos = 0
    while pos < len(data):
        tag, pos = varint(data, pos)
        if tag & 7 == 0:
            value, pos = varint(data, pos)
        elif tag & 7 == 2:
            size, pos = varint(data, pos)
            value, pos = data[pos:pos + size], pos + size
        else:
            sys.exit("error: unexpected format of geoip.dat")
        yield tag >> 3, value

path, tag, sha = sys.argv[1:]
nets = []
for _, entry in fields(open(path, "rb").read()):
    parts = list(fields(entry))
    if dict(parts[:1]).get(1, b"").upper() != b"RU":
        continue
    for number, value in parts:
        if number == 2:
            cidr = dict(fields(value))
            if len(cidr[1]) == 4:
                nets.append(ipaddress.ip_network((cidr[1], cidr.get(2, 0))))
if len(nets) < 5000 or min(n.prefixlen for n in nets) < 8:
    sys.exit("error: the RU entry looks wrong (%d networks)" % len(nets))
nets = list(ipaddress.collapse_addresses(nets + [ipaddress.ip_network(n) for n in EXTRA]))
out = ["# Russian IPv4 networks for `awg-client block-ru`. Written by tools/update-geodata.sh, do not edit.",
       "# Source: RU entry of v2fly/geoip@%s (geoip.dat sha256 %s)," % (tag, sha),
       "# adjacent networks merged, plus %s (Qrator)." % ", ".join(EXTRA),
       "# License CC-BY-SA-4.0; IP Geolocation by DB-IP (https://db-ip.com), CC-BY-4.0. Not covered by the kit's MIT license."]
sys.stdout.buffer.write(("\n".join(out + [str(n) for n in nets]) + "\n").encode())
EOF
install -m 644 "$tmp/ru-ipv4.txt" "$ROOT/geodata/ru-ipv4.txt"
echo "geodata/ru-ipv4.txt: $(grep -vc '^#' "$ROOT/geodata/ru-ipv4.txt") networks from v2fly/geoip@$TAG"
