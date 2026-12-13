# blankon-edge-monitoring

> **This is the `offline` branch.** Its `debian/` builds `blankon-edge-monitoring-offline` (see [Offline package](#offline-package)). The online package, `blankon-edge-monitoring`, is built from `main`. Both ship the same setup tool. When merging `main` into this branch, keep this branch's `debian/` and `build.sh`.

A Debian package for BlankOn Edge that provides `blankon-edge-monitoring-setup`. This is a whiptail TUI that installs and manages these services directly under systemd:

| Service | What it is | How it is installed | Unit(s) | Default port |
|---|---|---|---|---|
| Mikhmon | MikroTik hotspot monitor (users, vouchers, traffic) | [laksa19/mikhmonv3](https://github.com/laksa19/mikhmonv3) from GitHub into `/opt/mikhmon`, run by its own lighttpd + `php-cgi` | `blankon-mikhmon.service` (user `blankon-mikhmon`) | 8085 |
| Uptime Kuma | Uptime monitor | Release tarball from GitHub into `/opt/uptime-kuma`, then `npm ci`; Node.js comes from the archive | `uptime-kuma.service` (DynamicUser, data in `/var/lib/uptime-kuma`) | 3001 |
| Pi-hole | DNS ad blocker | Official installer, unattended, from a pre-seeded `/etc/pihole/pihole.toml` | `pihole-FTL.service` (Pi-hole's own) | 53 for DNS, 80 for the web UI (8081 if 80 is taken) |
| ntopng | Network traffic analysis (Community edition) | ntop's apt repository for Debian 13 (BlankOn 12 has the same libraries) | `ntopng.service` (ntop's own), plus `redis-server.service` | 3000 |
| Unbound | Private recursive DNS resolver | `unbound` and `dns-root-data` from the archive; settings in `/etc/unbound/unbound.conf.d/blankon-edge-monitoring.conf` | `unbound.service` | 5335 on 127.0.0.1 behind Pi-hole, or 53 as the network's DNS server |
| fail2ban | Bans addresses that guess SSH passwords | `fail2ban` and `nftables` from the archive; settings in `/etc/fail2ban/jail.d/blankon-edge-monitoring.local` | `fail2ban.service` | none |
| cloudflared | Cloudflare Tunnel: reach this machine's services from the internet without opening ports | Cloudflare's apt repository; the tunnel token goes in `/etc/blankon-edge-monitoring/cloudflared.env` (root only) | `blankon-cloudflared.service` (DynamicUser) | none (outbound only) |
| Docker | Containers | `docker.io`, `docker-cli` and `docker-compose` from the archive | `docker.service`, `docker.socket` | none |
| MRTG | Traffic, load and memory graphs | `mrtg`, `snmpd` and `lighttpd` from the archive | `blankon-mrtg.timer` (every 5 minutes), `blankon-mrtg-web.service` (its own lighttpd instance) | 8080 |

Nothing is bundled in the image: each service is downloaded when it is installed. The ntop and Cloudflare repositories stay configured while their service is installed, so `apt upgrade` updates ntopng and cloudflared; uninstalling the service removes the repository again.

## Use

```sh
sudo apt install ./build/blankon-edge-monitoring-offline_0.6.6_amd64.deb
sudo blankon-edge-monitoring-setup
blankon-edge-monitoring-setup --status   # plain-text status, no root needed
```

**First run.** Pick the services to install (Mikhmon, Uptime Kuma, Pi-hole and ntopng are checked at first; the others follow unchecked). If more than one of Mikhmon, Uptime Kuma, Pi-hole and ntopng is chosen, setup then asks whether they share **one admin account**. If they do, it asks once for a user name (lowercase, default `admin`) and a password (typed twice; empty = a random one, shown at the end). Otherwise each service asks for its own. Any password is accepted, except that a password for ntopng needs 5 to 128 characters within Latin-1: ntopng's login page cannot submit others. Then answer the questions:
- **Mikhmon:** its port, and its admin account unless shared (empty password = random one). Optionally a MikroTik router: name, address (`IP` or `IP:PORT`, API port 8728 by default), RouterOS user and password. Mikhmon is used here to monitor traffic, so the voucher settings (hotspot name and DNS name, the login address printed on vouchers) are not asked; set them in Mikhmon's settings if you sell vouchers. Setup tests whether the router's API port answers and warns if not. More routers can be added in Mikhmon's web interface.
- **Uptime Kuma:** its port, and its admin account unless shared. Setup creates that account at install, with SQLite as Kuma's database, so Kuma does not ask for one in the browser. It uses Kuma's own first-visit setup, or, for a password Kuma would call too weak there, writes the account into Kuma's database with Kuma's own code (Kuma is restarted for that). If Kuma's data was kept from an earlier install, its account stays.
- **Pi-hole:** if something else answers DNS on port 53, setup frees the port at install without asking: Unbound installed by setup moves behind Pi-hole (`127.0.0.1#5335`, used as Pi-hole's upstream), any other service is stopped and disabled. Only Docker and systemd-resolved are left alone; setup then explains instead. Then: the interface (if there are several), the upstream DNS, the web port, and the admin password unless shared. Leave the password empty to get a random one. If the interface got its address from DHCP, the tool offers to set a static one (see below). The upstream DNS is prefilled with 1.1.1.1, or with Unbound (`127.0.0.1#5335`) when Unbound is installed or chosen too.
- **ntopng:** its port, the interfaces to watch, and its admin account unless shared. ntopng's built-in `admin` gets the password (so admin / admin stops working); another user name is added as an administrator through ntopng's REST API.
- **Unbound:** with Pi-hole (installed or chosen), nothing: it listens on `127.0.0.1#5335` and Pi-hole uses it. It is installed before Pi-hole. Without Pi-hole, either the same, for a Pi-hole installed later, or as the network's DNS server on port 53 of a chosen interface (queries allowed from private networks); if that interface got its address from DHCP, setup offers a static one too.
- **fail2ban:** how many failed SSH logins in 10 minutes earn a ban, how long a ban lasts, and the addresses never banned (add the network you administer from).
- **cloudflared:** the tunnel token. Create the tunnel in the Cloudflare dashboard (Zero Trust > Networks > Tunnels), then paste its install command or just the token. Public hostnames are set in the dashboard. Install waits until Cloudflare registers a connection.
- **Docker:** the users who may run `docker` without sudo (they join the `docker` group).
- **MRTG:** its port, plus any routers or switches to graph, written as `community@address`.

An overview follows. The installation then runs behind a progress bar, and the addresses are shown at the end.

**Later runs** open a menu with the status of each service, plus:
- **Install more services:** shown only while some are missing. Installed services are never reinstalled.
- **Change settings:** reads the current settings from the system and changes them in place:
  - Pi-hole: web port, upstream DNS, network interface, admin password (through `pihole-FTL --config` and `pihole setpassword`, so changes made in Pi-hole's own web interface are seen too)
  - Unbound: where it answers (only while Pi-hole is not installed), and whether Pi-hole uses it
  - Uptime Kuma: port
  - ntopng: port, watched interfaces
  - Mikhmon: port, admin account
  - fail2ban: attempts, ban time, never-banned addresses; unban a banned address
  - cloudflared: the tunnel token
  - Docker: the users in the `docker` group
  - MRTG: port, other devices to graph
- **Enable or disable services:** a checklist of what runs now and at boot. Disabling keeps all settings and data.
- **Uninstall services:** some or all of them. Uptime Kuma, ntopng, Mikhmon, Docker and MRTG ask whether to delete their data too. Removing Unbound while Pi-hole uses it switches Pi-hole to 1.1.1.1. fail2ban, Unbound and Docker that were installed before this tool are left in place. Kept Mikhmon settings (admin, routers, logos) are offered again on reinstall. Pi-hole's own uninstaller always removes everything.

Pi-hole v6 serves its interface only under `/admin/`. Setup puts a redirect at `/` (and turns on `webserver.serve_all`), so `http://IP/` opens the admin page.

## Static address

A DNS server's address must not change. When the interface chosen for Pi-hole, or for Unbound as the network's DNS server, got its address from DHCP, setup offers **Set static** or **Keep DHCP**. With Keep DHCP, reserve the address in the router.

- **Questions:** the address, the subnet mask (`255.255.255.0` or `/24`), the gateway, and the DNS servers the machine itself uses. Each is prefilled with what DHCP gave.
- **Checks:**
  - The gateway is in the subnet.
  - The address is not the subnet's network or broadcast address.
  - For a new address, no other device answers on it (ping or ARP).
- **Applying:**
  - Setup writes `/etc/systemd/network/10-blankon-edge-IFACE.network`, which systemd-networkd uses instead of the image's `80-dhcp.network`.
  - The switch runs in a unit of its own (`systemd-run`), so it completes even when it cuts the SSH session setup runs in. The confirmation screen warns when that will happen.
- **Undo:** if the gateway does not answer from the new address within 30 seconds, setup removes the file and the interface goes back to DHCP.
- **Back to DHCP by hand:** delete the file, then run `networkctl reload && networkctl reconfigure IFACE`.
- **Other network managers:** where systemd-networkd does not manage the interface, setup only warns, as before.

## Files and state

- **`/var/lib/blankon-edge-monitoring/state`:** the chosen ports, plus the archive packages this tool installed (`OURS_PKGS`). Uninstalling a service purges those it used, unless another installed service still needs them (lighttpd is shared by MRTG and Mikhmon), then runs `apt-get autoremove`. Packages that were already on the system stay.
- **`/etc/blankon-edge-monitoring/`:**
  - `uptime-kuma.env`: the port.
  - `mrtg.cfg`: generated by `cfgmaker`, plus targets for load and memory.
  - `mrtg-lighttpd.conf`, `mikhmon-lighttpd.conf`
  - `snmp-community`: a random read-only community, allowed from 127.0.0.1 only via `/etc/snmp/snmpd.conf.d/blankon-edge-monitoring.conf`.
- **`/var/log/blankon-edge-monitoring-setup.log`:** the output of every install and uninstall.
- **The stock `lighttpd.service`** is disabled when this tool installs lighttpd. It would otherwise take port 80, which Pi-hole may want.
- **Removing the package** (`apt remove`) stops and disables the units it ships. Purging it also deletes `/etc/blankon-edge-monitoring` and the state file. Service data and Pi-hole stay; uninstall them from the TUI first.

## Offline package

`blankon-edge-monitoring-offline` (amd64) is the same tool with everything it installs bundled. Setup then downloads nothing, needs no network and runs faster. The package is much bigger. It conflicts with, replaces and provides `blankon-edge-monitoring`. The bundle sits in `/usr/share/blankon-edge-monitoring/offline/`; setup switches to offline mode when that folder holds a bundle (the menu title then says "(offline)").

What the bundle holds and how setup uses it:

- **`repo/`:** a local apt repository with every service's packages and their whole dependency closure, including ntopng (from ntop's repository), cloudflared (from Cloudflare's) and Pi-hole's dependencies. Setup runs apt with `APT_CONFIG=/usr/share/blankon-edge-monitoring/offline/apt.conf`, which reads this repository only; Pi-hole's installer inherits that.
- **`pihole/`:** Pi-hole's installer, patched at build time to clone Pi-hole's core and web repositories from bare copies in the bundle and to take FTL, its MAC vendor database and the default blocklist (StevenBlack's hosts list) from the bundle. During the install, `raw.githubusercontent.com` and `github.com` resolve to 127.0.0.1 through a temporary `/etc/hosts` line, because Pi-hole's blocklist builder waits for them otherwise. Afterwards the repositories point back at GitHub, for `pihole -up` once online. The blocklist stays the bundled file; add online lists in Pi-hole's web interface.
- **`uptime-kuma.tar.gz`:** `/opt/uptime-kuma` ready built: the release, its Node.js modules (built against the archive's Node.js) and its web interface.
- **`mikhmon.tar.gz`:** Mikhmon's source.
- **`keys/`:** ntop's and Cloudflare's repository keys. ntopng and cloudflared get their repositories added as online, so they update once the machine has network.
- **`VERSIONS`:** what was bundled.

## Build

```sh
./build.sh             # blankon-edge-monitoring-offline (amd64), in a BlankOn container, result in build/
./build.sh --refresh   # the same, fetching the bundle again
```

The bundle is fetched during the package build: `debian/rules` runs `offline/fetch-bundle.sh offline-bundle` unless `offline-bundle/VERSIONS` already exists, so a plain `dpkg-buildpackage` (or irgsh's pbuilder) works as long as the build has network. Root is not needed: the script uses a private apt configuration (this system's sources plus ntop's and Cloudflare's repositories) and changes nothing outside the bundle and a temporary directory. Its tools come from Build-Depends. `build.sh` keeps the bundle in `build/offline-bundle/` and links it as `offline-bundle`, so rebuilds skip the fetch.

The fetch takes the newest Pi-hole, FTL, Uptime Kuma release and Mikhmon commit, and the archive's, ntop's and Cloudflare's current packages. It does not use GitHub's API: versions come from `git ls-remote`. `KUMA_VERSION=2.5.13` or `MIKHMON_REF=<commit>` in the environment pins one. It stops if Pi-hole's installer no longer contains an address it patches.

The package is native (`3.0 (native)`). The units are shipped, but debhelper is told not to enable or start them; only the setup tool does that.
