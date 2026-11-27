# beryl

Scripts for my GL.iNet Beryl 7 (GL-MT3600BE) travel router.

## tailscale-setup.sh

Puts my Tailscale setup back after a firmware update, and updates Tailscale
when a new version is out.

### What it does

1. Installs the latest **official** Tailscale (arm64) from pkgs.tailscale.com,
   after checking it against Tailscale's published SHA-256 checksum.
   GL's firmware ships an older build.
2. Adds `--stateful-filtering=false` to GL's `/usr/bin/gl_tailscale`. Newer
   Tailscale needs it for exit nodes to work behind GL's firewall.
3. Makes the **side switch** turn the Tailscale exit node on and off.
   Off = traffic goes out directly; on = through the exit node last chosen in
   the GL panel. Tailscale stays connected either way. The switch goes through
   GL's own API, the same as the panel, so GL's leak rule is handled correctly.

It only restarts Tailscale when something changed, and it is safe to run again.

### Run it

Over **local** SSH from a device on the Beryl's WiFi (`ssh root@192.168.8.1`),
not over Tailscale, because Tailscale restarts partway through.

```sh
curl -fsSL https://raw.githubusercontent.com/benjaminmichoux/beryl/v1/tailscale-setup.sh | sh
```

The URL points at the `v1` tag, not `main`, so it always runs the version you
reviewed. Move to a newer tag deliberately.
Add `-s -- --force` after `sh` to reinstall the same Tailscale version.

Before running: Tailscale must be enabled in the GL panel, with a custom exit
node picked if you want the switch to have one to turn on.

### Undo

```sh
/usr/bin/gl_tailscale stop
cp /rom/usr/sbin/tailscale /rom/usr/sbin/tailscaled /usr/sbin/
cp /rom/usr/bin/gl_tailscale /usr/bin/gl_tailscale
/usr/bin/gl_tailscale restart
rm /etc/gl-switch.d/tailscale.sh
uci set switch-button.@main[0].func='none'; uci commit switch-button
sed -i '\|/etc/gl-switch.d/tailscale.sh|d' /etc/sysupgrade.conf
```

### Settings to keep in the GL panel

- **Advertise WAN Subnets: on.** Turning it off broke the exit node on 4.9.2.
  Just don't approve the WAN subnets it advertises in the Tailscale admin
  console (your home modem's network, hotel networks).
- **IP Masquerading: on.**
- **IPv6: off**, unless your exit node has IPv6 internet; otherwise IPv6
  traffic goes around the exit node.

### Credits

The approach, in particular the `--stateful-filtering=false` change, comes from
[Admonstrator/glinet-tailscale-updater](https://github.com/Admonstrator/glinet-tailscale-updater)
(MIT). This is a much smaller rewrite for one device and one install path, with
checksum verification added.

Written for firmware 4.9.2 and Tailscale 1.104.7.
