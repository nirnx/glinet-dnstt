#!/bin/sh
# Add the glinet-dnstt opkg feed for this router and install the DNSTT panel.
#
#   sh setup.sh             add the feed and install
#   sh setup.sh --dry-run   print what would happen, change nothing
#
# dnstt-client is a compiled binary, so the feed has one directory per opkg
# architecture and this script picks the router's. The feed is not signed;
# --force-signature covers firmwares whose opkg checks signatures.
set -e

BASE="https://nirnx.github.io/glinet-dnstt"
FEED="gldnstt"
FEEDS="/etc/opkg/customfeeds.conf"
PACKAGES="dnstt-client gl-sdk4-dnstt gl-sdk4-ui-dnsttview"

fetch() { # url, output file
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL -o "$2" "$1"
	else
		wget -q -O "$2" "$1"
	fi
}

# The router's own architecture is the highest-priority entry that is not one
# of the catch-alls.
ARCH="$(opkg print-architecture | awk '$2 != "all" && $2 != "noarch" && $3 + 0 >= prio { prio = $3 + 0; arch = $2 } END { print arch }')"
if [ -z "$ARCH" ]; then
	echo "ERROR: could not read this router's architecture from 'opkg print-architecture'." >&2
	exit 1
fi

URL="$BASE/$ARCH"
if ! fetch "$URL/Packages.gz" /dev/null; then
	echo "ERROR: cannot fetch $URL/Packages.gz" >&2
	echo "Either the router has no internet/DNS right now, or there is no dnstt-client build for '$ARCH' in this feed." >&2
	exit 1
fi

if [ "${1:-}" = "--dry-run" ]; then
	echo "would add: src/gz $FEED $URL"
	echo "then:      opkg update --force-signature"
	echo "           opkg install --force-signature $PACKAGES"
	exit 0
fi

touch "$FEEDS"
sed -i "/^src\/gz $FEED /d" "$FEEDS"
echo "src/gz $FEED $URL" >>"$FEEDS"

# `opkg update` exits non-zero when ANY configured feed fails or is unsigned,
# which says nothing about ours. Check that our list arrived instead.
opkg update --force-signature || true
LISTS_DIR="$(awk '$1 == "lists_dir" { print $NF }' /etc/opkg.conf 2>/dev/null)"
if [ ! -s "${LISTS_DIR:-/var/opkg-lists}/$FEED" ]; then
	echo "ERROR: the $FEED package list is missing after 'opkg update'." >&2
	exit 1
fi

# shellcheck disable=SC2086 # PACKAGES is a word list
opkg install --force-signature $PACKAGES

echo
echo "Done. Reload the router panel and open Applications -> DNSTT."
