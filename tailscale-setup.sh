#!/bin/sh
# Restores the Tailscale setup on a GL.iNet Beryl 7 (GL-MT3600BE) after a
# firmware update, or updates Tailscale when a new version is out:
#   1. official Tailscale binaries from pkgs.tailscale.com, checksum verified
#   2. --stateful-filtering=false in GL's gl_tailscale (needed for exit nodes)
#   3. the side switch turns the Tailscale exit node on and off
#
# Run it over local SSH (root@192.168.8.1), not over Tailscale: Tailscale
# restarts partway through.
#
# Usage: tailscale-setup.sh [--force]    # --force reinstalls even if already up to date

set -e

ARCH=arm64
PKGS=https://pkgs.tailscale.com/stable
BIN=/usr/sbin
GL=/usr/bin/gl_tailscale
GL_ROM=/rom/usr/bin/gl_tailscale
SWITCH=/etc/gl-switch.d/tailscale.sh
TMP=/tmp/beryl-tailscale
# Needs room for the archive plus the unpacked binaries (~70 MB in 1.104)
NEED_KB=150000

say() { echo "-> $*"; }
die() {
    echo "ERROR: $*" >&2
    rm -rf "$TMP"
    exit 1
}

# ------------------------------------------------------------------------------
# Preflight
# ------------------------------------------------------------------------------

[ -f /etc/glversion ] || die "this is not GL.iNet firmware"
[ "$(uname -m)" = aarch64 ] || die "expected an arm64 (aarch64) router, got $(uname -m)"
[ -x "$GL" ] || die "$GL not found. Enable Tailscale in the GL panel first."
command -v curl >/dev/null || die "curl is missing"
command -v jsonfilter >/dev/null || die "jsonfilter is missing"
case "${SSH_CLIENT%% *}" in
100.*) die "you are connected over Tailscale, which restarts during setup. Connect to root@192.168.8.1 instead." ;;
esac

# ------------------------------------------------------------------------------
# 1. Tailscale binaries
# ------------------------------------------------------------------------------

FILE=$(curl -fsSL "$PKGS/?mode=json" | jsonfilter -e "@.Tarballs.$ARCH") ||
    die "could not read the Tailscale package index"
VERSION=$(echo "$FILE" | sed -n "s/^tailscale_\(.*\)_$ARCH\.tgz\$/\1/p")
[ -n "$VERSION" ] || die "unexpected package name from Tailscale: '$FILE'"
CURRENT=$("$BIN/tailscale" version 2>/dev/null | head -n 1) || CURRENT=none

if [ "$VERSION" = "$CURRENT" ] && [ "$1" != "--force" ]; then
    say "Tailscale $CURRENT is already the latest, keeping it"
    INSTALL=0
else
    say "Installing Tailscale $VERSION (currently $CURRENT)"
    INSTALL=1
    free_kb=$(df -k /tmp | awk 'NR == 2 { print $4 }')
    [ "$free_kb" -ge "$NEED_KB" ] || die "not enough room in /tmp: ${free_kb} KB free, ${NEED_KB} KB needed"

    rm -rf "$TMP"
    mkdir -p "$TMP"
    curl -fsSL -o "$TMP/$FILE" "$PKGS/$FILE" || die "download failed: $PKGS/$FILE"
    want=$(curl -fsSL "$PKGS/$FILE.sha256") || die "could not fetch the checksum for $FILE"
    have=$(sha256sum "$TMP/$FILE" | cut -d ' ' -f 1)
    [ "$want" = "$have" ] || die "checksum mismatch for $FILE (expected $want, got $have)"
    say "Checksum OK"

    tar xzf "$TMP/$FILE" -C "$TMP"
    SRC="$TMP/${FILE%.tgz}"
    [ -f "$SRC/tailscale" ] && [ -f "$SRC/tailscaled" ] || die "binaries not found in $FILE"

    # Copy next to the old binaries first, so a full flash fails here
    # while the working version is still in place
    cp "$SRC/tailscale" "$BIN/tailscale.new" || die "could not write to $BIN (flash full?)"
    cp "$SRC/tailscaled" "$BIN/tailscaled.new" || die "could not write to $BIN (flash full?)"
    chmod 755 "$BIN/tailscale.new" "$BIN/tailscaled.new"
fi

# ------------------------------------------------------------------------------
# 2. gl_tailscale: --stateful-filtering=false
# ------------------------------------------------------------------------------

ROUTES_LINE='param="--advertise-routes=$routes"'
if grep -q -- '--stateful-filtering=false' "$GL"; then
    say "gl_tailscale already has --stateful-filtering=false"
    PATCH=0
else
    # Start from GL's original so repeated runs never stack edits
    [ -f "$GL_ROM" ] && cp "$GL_ROM" "$TMP.gl_tailscale" || cp "$GL" "$TMP.gl_tailscale"
    grep -qF "$ROUTES_LINE" "$TMP.gl_tailscale" ||
        die "the line $ROUTES_LINE is not in gl_tailscale. GL changed the script; it needs a new patch."
    sed -i 's|param="--advertise-routes=$routes"|param="--advertise-routes=$routes --stateful-filtering=false"|' "$TMP.gl_tailscale"
    PATCH=1
fi

# ------------------------------------------------------------------------------
# Apply 1 and 2 with a single Tailscale restart
# ------------------------------------------------------------------------------

if [ "$INSTALL" = 1 ] || [ "$PATCH" = 1 ]; then
    say "Stopping Tailscale"
    "$GL" stop >/dev/null 2>&1 || true
    if [ "$INSTALL" = 1 ]; then
        mv -f "$BIN/tailscale.new" "$BIN/tailscale"
        mv -f "$BIN/tailscaled.new" "$BIN/tailscaled"
    fi
    if [ "$PATCH" = 1 ]; then
        cp "$TMP.gl_tailscale" "$GL"
        chmod 755 "$GL"
        say "Patched gl_tailscale"
    fi
    say "Starting Tailscale"
    "$GL" restart >/dev/null 2>&1 || true
    sleep 5
fi
rm -rf "$TMP" "$TMP.gl_tailscale"

# ------------------------------------------------------------------------------
# 3. Side switch = exit node on/off
# ------------------------------------------------------------------------------

say "Installing the switch script $SWITCH"
mkdir -p /etc/gl-switch.d
cat >"$SWITCH" <<'EOF'
#!/bin/sh
# Toggle switch: on = send traffic through the saved Tailscale exit node,
# off = no exit node (Tailscale itself stays connected).
# Goes through GL's own API like the admin panel, so GL also adds and
# removes its exit-node leak rule (ip rule "iif br-lan blackhole").

action=$1
saved=/etc/tailscale/switch_exit_node
current=$(uci -q get tailscale.settings.exit_node_ip)

flag() {
    [ "$(uci -q get tailscale.settings.$1)" = "1" ] && echo true || echo false
}

set_exit_node() {
    ubus call gl-session call "{\"module\":\"tailscale\",\"func\":\"set_config\",\"params\":{\"enabled\":$(flag enabled),\"lan_enabled\":$(flag lan_enabled),\"wan_enabled\":$(flag wan_enabled),\"masq\":$(flag masq),\"run_exit_node\":$(flag run_exit_node),\"exit_node_ip\":\"$1\"}}" >/dev/null
}

if [ "$action" = "on" -a -z "$current" ];then
    ip=$(cat "$saved" 2>/dev/null)
    [ -n "$ip" ] || exit 0
    set_exit_node "$ip"
fi

if [ "$action" = "off" -a -n "$current" ];then
    echo "$current" > "$saved"
    set_exit_node ""
fi

sleep 5
EOF
chmod 755 "$SWITCH"

if uci -q get switch-button.@main[0] >/dev/null; then
    uci set switch-button.@main[0].func='tailscale'
    uci commit switch-button
    say "Side switch set to: tailscale"
else
    say "No switch-button config on this device, skipping the switch setting"
fi

# Keep the switch script through future firmware updates
grep -qxF "$SWITCH" /etc/sysupgrade.conf 2>/dev/null || echo "$SWITCH" >>/etc/sysupgrade.conf

# ------------------------------------------------------------------------------
# Report
# ------------------------------------------------------------------------------

echo
say "Tailscale: $("$BIN/tailscale" version 2>/dev/null | head -n 1)"
if "$BIN/tailscale" debug prefs 2>/dev/null | grep -q '"NoStatefulFiltering": true'; then
    say "Stateful filtering: off (good for exit nodes)"
else
    echo "WARNING: stateful filtering is still on. Check the GL panel's Tailscale page." >&2
fi
say "Exit node: $(uci -q get tailscale.settings.exit_node_ip || echo none)"
say "Done. Flip the side switch to test: off = direct, on = through the exit node."
