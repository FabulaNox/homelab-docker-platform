<div align="center">

# NoxLab Docker infrastructure

**A tiered Docker platform for a single host - boot-ordered by systemd, self-healing on start, behind one hardened reverse proxy.**

[Why tiers](#why-tiers-not-one-flat-compose) · [Architecture](#architecture) · [Set up](#set-up) · [Part of NoxLab ↗](https://github.com/FabulaNox/NoxLab)

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

</div>

---

A **tiered Docker platform for a single host** - boot-ordered by systemd,
self-healing on start, behind one hardened reverse proxy. This is the
reference architecture I run on a single second-hand workstation that serves a
small org's worth of services; addresses and names here are abstracted
(RFC 5737 ranges, `example.com`), so it shows the structure, not my allocations.

The point of the design: a single box should come up the **same way every time**,
**survive a leftover from a previous layout**, and never let one container reach
another it has no business reaching.

## Contents

- [Why tiers, not one flat compose](#why-tiers-not-one-flat-compose)
- [Architecture](#architecture)
- [Layout](#layout)
- [Set up](#set-up)
- [Reliability: boot ordering + self-heal](#reliability-boot-ordering--self-heal)
- [Maintain](#maintain)
- [Gotchas](#gotchas)
  - [The cert store nobody could read](#the-cert-store-nobody-could-read)
  - [The reboot that ate itself](#the-reboot-that-ate-itself)

---

## Why tiers, not one flat compose

A single big `docker-compose.yml` has two problems this avoids:

1. **There is a real order to things.** The box serves its own DNS, so
   resolution has to come up *first*. Then the reverse proxy (Traefik): it is
   the single TLS termination point and the only cert authority, so it has to be
   up before the apps it fronts. Tiers let systemd sequence that dependency graph
   deterministically instead of leaving it to chance.
2. **Isolation.** A flat network lets every container reach every other one.
   Tiers run on separate bridges, so a container in the apps tier cannot talk to
   the Git/CI tier laterally.

## Architecture

```
              :80 / :443 (host)
                    |
        +-----------v-----------+         tier 0 - ingress
        |  Traefik (host net)   |         single TLS front door + cert authority
        |  cap_drop: ALL,       |         (unprivileged, read-only rootfs)
        |  read_only rootfs     |
        +-----+-----------+-----+
              |           |               tier 1 - stateful, each on its own bridge
     +--------v--+     +--v-----------+
     | apps_net  |     | gitlab_net   |   no lateral path between bridges;
     | cv-site   |     | gitlab + 2   |   both reachable only through tier 0
     +-----------+     | CI runners   |
                       +--------------+
```

- **Tier 0** runs Traefik with **host networking**, dropped capabilities
  (`cap_drop: ALL`, only `NET_BIND_SERVICE` added back), a **read-only root
  filesystem**, `no-new-privileges`, and memory/PID limits. It terminates all
  TLS with a wildcard cert via a DNS-01 ACME challenge (no inbound port 80
  needed).
- **Tier 1** holds the stateful services, **each on its own bridge**
  (`apps_net`, `gitlab_net`), reachable only through tier 0.
- Resolver and proxy endpoints bind **loopback aliases** (`127.0.0.10-12`), not a
  NIC, so nothing cares which link is up.

## Layout

```
compose/
  tier0/
    docker-compose.yml      Traefik (host net, hardened)
    traefik.yml             static config (entrypoints, ACME)
    dynamic.yml.tmpl        routers + services + middleware (rendered at boot)
    config/                 rendered dynamic.yml lands here
    .env.example            ACME DNS-provider token (copy to .env)
  tier1/
    apps/docker-compose.yml   the public static site, on apps_net
    gitlab/docker-compose.yml GitLab CE + internal/external CI runners, on gitlab_net
systemd/
  docker-tier0.service           + .d/preflight.conf
  docker-tier1-apps.service      + .d/preflight.conf
  docker-tier1-gitlab.service    + .d/preflight.conf
scripts/
  net-topology-setup.sh   loopback aliases, resolv.conf pin, render dynamic.yml (LKG fallback)
  tier-preflight.sh        self-heal: clear a foreign squatter before `compose up`
```

## Set up

1. **Topology first.** `net-topology-setup.sh` creates the loopback aliases,
   pins `/etc/resolv.conf` at the alias, and renders `dynamic.yml` from the
   template (falling back to a last-known-good copy if the render fails). Wire it
   as `net-topology.service` (oneshot).
2. **Tier 0.** Copy `.env.example` to `.env` with your DNS-provider API token,
   then `docker compose up -d` in `tier0/`. Traefik claims the wildcard cert.
3. **Tier 1.** `docker compose up -d` in `tier1/apps` and `tier1/gitlab`.
4. **Hand it to systemd.** Install the units; `tier0.target` gates tier 1 so the
   ordering is enforced on every boot (see below).

## Reliability: boot ordering + self-heal

systemd sequences the whole platform so it comes up identically every time:

```
net-topology.service  ->  docker-tier0 (Traefik)  ->  tier0.target
                                                         |
                          docker-tier1-apps  +  docker-tier1-gitlab  (parallel)
```

Tier 1 units declare `After=tier0.target` / `Requires=tier0.target`, so apps
never start before the proxy and DNS exist.

**Deterministic ordering is not the same as resilient ordering** - ordering
assumes every step *can* start. A leftover container from an earlier layout
(kept alive by `restart: unless-stopped`) can squat a managed `container_name`
and dead-end the boot with a name conflict. So each unit runs
`tier-preflight.sh` as `ExecStartPre`: before `compose up`, it removes any
container squatting a managed name **only if that container belongs to a
different compose project (or none)** - the legitimate tier-owned container is
never touched. A **tier-aware circuit breaker** stops it fighting a persistent
recreator: bounded removals, then it logs `CRITICAL` and (for the foundational
tier) exits cleanly rather than hard-failing the box.

## Maintain

- **Add a service:** add a router + service block to `dynamic.yml.tmpl`, put the
  container on the right tier bridge, rebuild that tier. The service gets HTTPS
  and its access rule from config, not from opening a port.
- **Certs renew themselves** via the DNS-01 challenge; nothing inbound is needed.
- **Check ordering after changes:** `systemctl list-dependencies tier0.target`.

## Gotchas

### The cert store nobody could read

**Symptom.** TLS stopped renewing; the renewal script failed *silently*, and
fixing the script did not bring certs back. From the floor it looked like a *DNS*
outage, because the DoH resolver is served over the same wildcard cert.

**Root cause.** `acme.json` (the proxy's cert store) was owned by my user, not
root. Traefik runs unprivileged (`cap_drop: ALL`), so it has no
`CAP_DAC_OVERRIDE` - even root *inside* the container honours file ownership. It
could not read its own cert store and silently fell back to a self-signed cert.

**Fix.** `acme.json` owned `root`, mode `600`. ("TLS up but every client screams"
is the tell for a self-signed fallback.)

**Lesson.** Capabilities you drop are capabilities you then have to honour: once
`CAP_DAC_OVERRIDE` is gone, file ownership is load-bearing.

### The reboot that ate itself

**Symptom.** After a routine reboot the whole stack came up broken - tier 0
failed, both tier 1 units cascaded into dependency failure.

**Root cause.** A leftover container from a previous layout had grabbed the name
tier 0's proxy wanted, so `compose up` hit a name conflict and the unit failed;
everything that `Requires=` it refused to start. (Separately, an unpinned runner
had raced for a pinned IP.)

**Fix.** The self-heal preflight above (clear the foreign squatter before
`compose up`) plus pinning every container IP that must be stable.

**Lesson.** A single stale artifact from an old layout can dead-end an
otherwise-correct dependency graph - the start path has to clean up after the
past, not just sequence the present.

---

*Abstracted reference architecture - example addresses and names throughout.*

## License

[MIT](LICENSE) - configs, scripts, and docs are free to adapt.
