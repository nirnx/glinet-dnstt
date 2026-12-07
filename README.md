# glinet-dnstt

An opkg feed that puts a [dnstt](https://www.bamsoftware.com/software/dnstt/) DNS
tunnel client on a GL.iNet router (firmware 4.x) and gives it a page in the admin
panel: **Applications → DNSTT**.

dnstt carries TCP inside DNS queries (DNS over HTTPS, DNS over TLS or plain UDP)
to a dnstt server you run yourself. It is slow, but it gets out of networks
where DNS is the only thing that does.

## Install

On the router, over SSH:

```sh
curl -fsSL https://nirnx.github.io/glinet-dnstt/setup.sh -o /tmp/setup.sh
sh /tmp/setup.sh
```

`setup.sh` adds the feed for the router's architecture and installs three
packages. `sh /tmp/setup.sh --dry-run` only prints what it would do. Reload the
panel afterwards; the page is under **Applications → DNSTT**.

By hand, for `aarch64_cortex-a53` (see `opkg print-architecture`):

```sh
echo 'src/gz gldnstt https://nirnx.github.io/glinet-dnstt/aarch64_cortex-a53' >> /etc/opkg/customfeeds.conf
opkg update --force-signature
opkg install --force-signature dnstt-client gl-sdk4-dnstt gl-sdk4-ui-dnsttview
```

The feed is not signed; `--force-signature` is for firmwares whose opkg checks
signatures and is harmless on the others.

Updates arrive like any other package: `opkg update`, then
`opkg upgrade dnstt-client gl-sdk4-dnstt gl-sdk4-ui-dnsttview`.

## Settings

| Field | Meaning |
|---|---|
| Enable | Run the client, now and on every boot. |
| Transport | DNS over HTTPS, DNS over TLS, or plain DNS over UDP. |
| Resolver | DoH: an `https://` URL. DoT: `host:port`. UDP: `host[:port]`, or **empty** to use the DNS server the upstream network handed out, which is the resolver a captive network still answers. |
| Tunnel domain | The DNS zone delegated to your dnstt server, e.g. `t.example.com`. |
| Server public key | The 64 hex digits from `dnstt-server -gen-key`. |
| Local port | TCP port on the router that leads into the tunnel (1024 or higher). |
| Allow LAN access | Off: the port listens on `127.0.0.1` only. On: it listens on the router's LAN address, so devices on the LAN can use it. The stock firewall keeps it closed to the WAN and to the guest network either way. |
| Tailscale through the tunnel | Shown when the router has Tailscale. Sends the router's own Tailscale through the tunnel; see [below](#tailscale-through-the-tunnel). |

The page also shows whether the client is running, the resolver it actually
uses, and its recent log lines. The settings live in `/etc/config/dnstt`.

## What you get on the local port

One TCP port. Every connection to it comes out on the server side at the single
address `dnstt-server` was told to forward to. What that is is your choice when
you start the server:

- an SSH daemon: `ssh -p 7000 user@192.168.8.1` logs in to the server through
  the tunnel, and `ssh -D` on top of that gives you a SOCKS proxy;
- a SOCKS proxy: point a browser or system proxy at `192.168.8.1:7000`.

This package does not route the LAN's traffic into the tunnel by itself.

## Server side

You need a server with a public IP address and a domain you control. In short
(the [dnstt documentation](https://www.bamsoftware.com/software/dnstt/) has the
details):

1. DNS: an `A` record `tns.example.com` for the server, and an `NS` record
   delegating `t.example.com` to `tns.example.com`.
2. On the server:

   ```sh
   dnstt-server -gen-key -privkey-file server.key -pubkey-file server.pub
   dnstt-server -udp :5300 -privkey-file server.key t.example.com 127.0.0.1:22
   ```

   and redirect UDP port 53 to 5300.
3. In the panel: tunnel domain `t.example.com`, public key from `server.pub`.

## Tailscale through the tunnel

If the router also runs Tailscale against a control server of your own
(Headscale) whose built-in DERP relay is the tailnet's only relay, the tunnel
can carry Tailscale itself. Everything behind the router then keeps using the
tailnet, subnet routes and exit node included, on a network that lets nothing
but DNS out, and no device needs a proxy setting.

Tailscale needs to reach one place for this, the control server's HTTPS port,
and one place is what a dnstt tunnel has:

1. Run `dnstt-server` on the machine that serves the control server and let it
   forward there, for example to `127.0.0.1:443`. Nothing new is exposed: that
   port is public already and only talks to registered nodes.
2. In the panel switch on **Tailscale through the tunnel** and apply.

While the tunnel is enabled the service then keeps three things in place, and
removes them when it stops:

- connections the router itself opens to the control server are handed to the
  local tunnel port (`nat` table, chain `dnstt_ts`);
- direct connections to it, the plain-HTTP port included, are refused, so
  Tailscale takes the tunnel at once instead of waiting for a timeout
  (`filter` table, chain `dnstt_ts`);
- the tunnel client's own packets always use the main routing table (`ip rule`
  at priority 5200). Without that an exit node would route the tunnel into the
  tailnet that depends on it.

A firewall restart, which the panel's own Tailscale page causes, removes every
chain. The package registers a firewall include (`firewall.dnstt` in
`/etc/config/firewall`) through which the service puts its chains back about a
second later.

The control server's name and port are read from Tailscale when you save, and
its IPv4 address is looked up once, then kept; switch the option off and on to
look it up again. On a network that still passes UDP, Tailscale keeps sending
data peer to peer; only its control and relay connections use the tunnel.

Devices behind the router reach the tailnet, and the internet through an exit
node, only if the router hides them behind its own tailnet address. Switch on
**IP Masquerading** on the panel's Tailscale page, which offers it when you
pick an exit node, or advertise the LAN subnet and approve that route on the
control server.

The link is narrow, and the background traffic of a single laptop fills it. For
a shell alone, leave the exit node off and hop through the router, which keeps
everything else the laptop sends out of the tunnel:

```sh
ssh -J root@192.168.8.1 user@host-in-the-tailnet
```

Expect it to be slow. Measured on the router below, downloading through the
tailnet with everything but DNS blocked: about 10 kB/s through the upstream
network's resolver, 14 kB/s through DoH, and 125 to 165 kB/s with the resolver
set to the dnstt server itself (plain DNS, `server-address:53`), which works
wherever DNS to arbitrary servers is let through.

## Packages

| Package | Architecture | Contents |
|---|---|---|
| `dnstt-client` | per router | `/usr/bin/dnstt-client`, a static Go binary |
| `gl-sdk4-dnstt` | all | procd service `/etc/init.d/dnstt`, the panel's rpc object, default settings |
| `gl-sdk4-ui-dnsttview` | all | the panel page and its menu entry |

The service runs the client as an unprivileged user of its own, `dnstt`, which
the package creates, and restarts it whenever it exits.
All files are listed in `/lib/upgrade/keep.d`, so that a firmware upgrade that
keeps settings keeps them too.

Installing or upgrading does not reload or restart nginx. The panel caches an
rpc object for as long as an nginx worker lives, so the object this package
registers is a small stub that runs the actual code from
`/usr/share/dnstt/rpc.lua` on every call; an upgrade takes effect at once.

### One change to dnstt-client

The binary is the upstream release named in
[`packages/dnstt-client/control`](packages/dnstt-client/control), fetched through
the Go module proxy, with one patch:
[`patches/0001-dnstt-client-exit-when-session-closes.patch`](patches/0001-dnstt-client-exit-when-session-closes.patch).

A dnstt-client process carries a single session. When that session times out
(two to four minutes without an answer, for instance after the uplink or the
server was gone for a while) upstream keeps running and fails every new
connection. With the patch the client exits instead and procd starts a fresh
one, so the tunnel comes back on its own.

## Build

```sh
tools/build.sh        # -> _site/, the feed as it is published
```

Needs `go`, `python3` and `patch`; no OpenWrt SDK. The GitHub workflow runs the
same script and publishes `_site/` on GitHub Pages on every push to `main`.

To add a router architecture, add a line to `TARGETS` in `tools/build.sh` and
link the new directory from `index.html`.

## Status

Checked on a GL-MT3600BE (Beryl 7), firmware 4.9.2, `aarch64_cortex-a53`:

- install through `setup.sh`, upgrade from the feed (settings kept, nginx left
  alone) and removal;
- the panel page: saving, validation messages, restart, enable and disable;
- a tunnel in plain-UDP mode against a dnstt-server on the LAN, with and
  without LAN access, the client running as an unprivileged user;
- the client coming back by itself after the server had been gone, and a
  client started while the server was unreachable connecting once it appeared;
- memory: the client took about 5 MB when idle and stayed under 12 MB while
  moving data;
- Tailscale through the tunnel against a Headscale server, with the router's
  WAN passing nothing but DNS to the network's resolver: Tailscale switched on
  and an exit node picked through the panel's own backend, SSH logins from a
  LAN device through two exit nodes and through `ssh -J` with no exit node,
  and the rules coming back after the firewall restarts the panel causes;
- a reboot, with the tunnel off and with the tunnel and Tailscale on: in the
  second case the client, the rules and Tailscale's connection through the
  tunnel were all back by the time the boot sequence had finished.

DoH was also run against a public resolver with a real delegated domain behind
it. DoT was only checked as far as the client starting and querying a public
resolver without logging an error. Not checked at all: a network with a real
captive portal, a firmware upgrade, other routers and architectures.

## Uninstall

```sh
opkg remove gl-sdk4-ui-dnsttview gl-sdk4-dnstt dnstt-client
sed -i '/^src\/gz gldnstt /d' /etc/opkg/customfeeds.conf
rm -f /etc/config/dnstt        # your settings, kept by opkg remove
```

The `dnstt` user and group the package created stay in `/etc/passwd` and
`/etc/group`; they are harmless and can be deleted by hand.

## Credits

- [dnstt](https://www.bamsoftware.com/software/dnstt/) by David Fifield, public
  domain (CC0).
- The idea of a GL.iNet panel plug-in served from a GitHub Pages opkg feed, and
  the notes on how the panel loads views and rpc objects, come from
  [DigitalCyberSoft/glinet-sshkeymanagement](https://github.com/DigitalCyberSoft/glinet-sshkeymanagement).
