# My Proxmox Homelab

A used office PC turned into a home server that runs our recipes and meal planning, backs itself up, and sits behind real HTTPS and single sign-on. I can reach it from anywhere, and none of it depends on a paid subscription.

I built it to learn. I work in cloud and identity for a living, and I wanted a place where I could break things, fix them, and understand the plumbing instead of just clicking through someone else's setup. This repo is the notes I wish I'd had at the start, written so you can follow along and build your own.

> **Status:** the core platform is done (Phases 1-5). Network segmentation, offsite backups and more apps are on the [roadmap](#roadmap).

---

## Why I built this

**Learning.** Identity, backup and recovery, networking and virtualization are what I work with at my job. Doing them at home, on my own hardware, with nobody to blame but me, is the fastest way I know to actually understand them.

**Privacy.** I'd rather our recipes, meal plans, and eventually photos and passwords live on a box in our apartment than in some company's cloud.

**No subscriptions.** Self-hosted apps replace a stack of paid services. The only recurring cost is a $11/year domain.

**Access anywhere.** With Tailscale, it all works from my phone at the grocery store exactly like it does on the couch, and nothing is exposed to the public internet.

**A real problem to solve.** Every Sunday morning, right before we hit Walmart, Publix and Costco, we'd end up arguing over what we actually wanted to eat that week. It ate way too much time because neither of us knew. Now we plan meals together in **Tandoor** (a self-hosted recipe manager), build the shopping list from the plan, and walk into each store knowing what we need. Tandoor is the reason the rest of the lab exists, and it's the first thing we actually use every week.

---

## Architecture

```mermaid
flowchart TB
    subgraph Clients["Clients (on the tailnet)"]
        PC["PC / browser"]
        Phone["Phone (kitshn app)"]
    end

    TS(("Tailscale<br/>private overlay network"))

    subgraph LAN["Home LAN 192.168.1.0/24"]
        Pi["Raspberry Pi<br/>Pi-hole + Tailscale"]

        subgraph PVE["Proxmox VE host (HP EliteDesk 800 G4)"]
            subgraph EDGE["VM 103: edge-identity (disk on NVMe)"]
                Traefik["Traefik v3<br/>wildcard TLS via Cloudflare DNS-01"]
                Authentik["Authentik<br/>OIDC identity provider + MFA"]
            end
            subgraph APPS["VM 101: docker-apps (disk on NVMe)"]
                Tandoor["Tandoor recipes<br/>+ PostgreSQL"]
            end
            subgraph PBSVM["VM 102: Proxmox Backup Server"]
                Datastore[("Backup datastore<br/>2 TB on the 8 TB HDD")]
            end
        end
    end

    CF["Cloudflare DNS<br/>*.lab.yourdomain.com to tailnet IP"]

    PC --> TS
    Phone --> TS
    TS --> Traefik
    CF -. "name resolution" .-> PC
    Traefik -->|"HTTPS recipes.lab"| Tandoor
    Traefik -->|"HTTPS auth.lab"| Authentik
    Tandoor -. "OIDC login" .-> Authentik
    APPS -->|"nightly backup 02:00"| Datastore
    EDGE --> Datastore
```

**How a request flows:** my phone or PC joins the tailnet. `recipes.lab.yourdomain.com` is a normal public DNS name, but it points at a private Tailscale address, so it only works for my devices. Traefik answers with a real Let's Encrypt wildcard certificate and routes to the right app. Nothing is port-forwarded to the internet.

---

## Hardware

| Part | Detail |
|---|---|
| Host | HP EliteDesk 800 G4 SFF, i7-8700, 32 GB RAM (used) |
| Boot | 240 GB SATA SSD (Proxmox) |
| VM storage | 1 TB NVMe (LVM-thin) |
| Bulk storage | 8 TB WD Red (used) for backups and media |
| Extra | Raspberry Pi for Pi-hole and Tailscale |

I bought the 8 TB drive used, so before trusting it I ran a long SMART test and now re-check its reallocated and pending sectors every month. It's never the only copy of anything.

---

## What's running

| VM | What it does | Specs |
|---|---|---|
| 9000 | Ubuntu 24.04 cloud-init **template** I clone everything from | 32 GB disk |
| 101 `docker-apps` | Docker host for Tandoor + PostgreSQL | 4 vCPU, 8 GB, 100 GB |
| 102 `pbs` | Proxmox Backup Server | 2 vCPU, 4 GB, 32 GB OS + 2 TB data |
| 103 `edge-identity` | Traefik + Authentik (+ Tailscale) | 2 vCPU, 4 GB, 40 GB |

---

## How I built it

Config for each step lives in [`configs/`](configs).

### Phase 1: Hypervisor and storage
Installed **Proxmox VE 9** on the SATA SSD with a static IP, added the NVMe as **LVM-thin** for VM disks, and the big HDD as directory storage. Then I checked the used drive with SMART before putting anything on it.

![Proxmox storage: local, local-lvm, nvme-vm, media and PBS backup storage](docs/01-proxmox-storage.png)
![SMART check showing stable reallocated sectors and zero pending](docs/02-smart-check.png)

### Phase 2: A VM template I can clone
Built an **Ubuntu 24.04 cloud-init template** with the QEMU guest agent baked in and my SSH key injected, with no password login. A new VM is now: clone, set a name and IP, boot, SSH in.

### Phase 3: Backups, and proving they work
A backup you've never restored is a hope, not a backup. So:

- **Proxmox Backup Server** runs in its own VM, with its datastore on the big HDD.
- The Proxmox host writes to it with a **least-privilege user** (`DatastoreBackup`), so a compromised host can't wipe the backups.
- Nightly job at 02:00. Prune keeps **7 daily / 4 weekly / 3 monthly**. Weekly garbage collection and verify jobs keep it healthy.
- **Restore test:** I restored VM 101 into a throwaway VM with its network disconnected (so it couldn't fight the original for an IP), confirmed it booted, then deleted it. Measured **recovery time about 2 minutes**, and at worst I lose **24 hours** of data.

![Restoring VM 101 from PBS to a new VM ID](docs/03-pbs-restore-test.png)
![PBS garbage collection (Sundays 03:00) and daily prune (7/4/3)](docs/04-pbs-prune-and-gc.png)
![PBS weekly verify job](docs/05-pbs-verify-job.png)

> Honest limitation: the backups live in the same box as the data. A fire or a power surge takes both. Offsite backup is next on the list.

### Phase 4: Real HTTPS, no scary browser warnings
- Registered a domain at Cloudflare and pointed `*.lab` at the server's **Tailscale IP**, which is private, so only my devices can reach it.
- **Traefik v3** gets a Let's Encrypt **wildcard certificate** using the **DNS-01** challenge, which proves I own the domain through DNS, so I don't have to open a single inbound port.
- The Cloudflare API token is scoped to DNS edits on one zone and handed to Traefik as a **Docker secret file**, never written in a compose file or committed.
- A Docker provider handles apps on the same VM and a file provider handles apps on other VMs (like Tandoor).

![Valid HTTPS certificate on a lab hostname, issued by Let's Encrypt](docs/07-https-padlock.png)

### Phase 5: One login for everything
**Authentik** is the identity provider, with MFA on the admin account, a separate everyday user, and a local break-glass admin in case SSO ever breaks. Tandoor signs in through it using OIDC. Local password login stays on as a fallback because the Android app (kitshn) needs it.

![Authentik login shown when signing in to Tandoor](docs/06-authentik-login.png)

---

## Build your own

You'll need a Proxmox host, a domain on Cloudflare, and a free Tailscale account.

1. Install Proxmox VE and add your storage (Phase 1).
2. Build the cloud-init template, then clone VMs for your apps, PBS and the edge (Phase 2).
3. Install PBS, create the datastore and a least-privilege backup user, add it as storage in Proxmox, then schedule backup, prune, GC and verify (Phase 3).
4. On the edge VM: install Docker and Tailscale, copy [`configs/traefik`](configs/traefik), create `secrets/cf_api_token`, and `docker compose up -d`. Add a `*.lab` DNS record pointing at the VM's Tailscale IP (Phase 4).
5. Install Authentik from its official compose file and add [`compose.override.yml`](configs/authentik/compose.override.yml) to put it on the proxy network (Phase 5).
6. Deploy Tandoor from [`configs/tandoor`](configs/tandoor), add the OIDC settings, and create the provider and application in Authentik.

---

## Things that went wrong (and what I learned)

This is the part I learned the most from.

| What broke | Why | The fix |
|---|---|---|
| Traefik returned 404 for Tandoor | Tandoor lives on a different VM and I never gave Traefik a route to it | Added a file-provider route in `dynamic/tandoor.yml` |
| The route silently didn't work | Copy/paste ate the backticks in the `Host()` rule | Put them back. Lesson: validate configs, don't trust pasted text |
| SSO said "signup closed" | The Authentik identity wasn't linked to an existing Tandoor user | Turned on email-based account matching |
| Email matching still skipped | Authentik sent `email_verified: false`, and Tandoor refuses to link unverified emails | Wrote a custom Authentik **scope mapping** that returns `true`, and **removed the default email mapping** that was quietly overriding mine |
| A restore could have clashed with the live VM | A restored clone has the same identity as the original | Disconnected its NIC before the first boot |

The habit that fixed most of these: read the app's **actual log** instead of the vague error in the browser, and when SSO is involved, check what the identity provider is really sending (Authentik's provider **Preview** tab shows the exact claims).

---

## Security choices

- No port forwarding. Everything is reachable only through Tailscale.
- Secrets live in files or are typed at prompts on the server, never committed and never pasted into chats.
- Break-glass local admins on both Authentik and Tandoor, with unique passwords.
- Least-privilege backup user, and the backup server doesn't back itself up.
- Real certificates instead of clicking through warnings.

---

## Roadmap

- [ ] pfSense router on its own subnet, then Pi-hole as network-wide DNS
- [ ] Managed PoE switch and an access point, with VLANs
- [ ] Offsite backups (restic to Backblaze B2) before I put irreplaceable data like photos on here
- [ ] More apps behind Traefik and Authentik: Vaultwarden, Jellyfin, Immich
- [ ] Monitoring and alerts
- [ ] Keep tuning Tandoor: supermarket-specific shopping lists for Walmart, Publix and Costco, meal-plan templates

---

## What this covers

Virtualization (Proxmox/KVM), Linux administration, Docker and Compose, reverse proxying and certificates (Let's Encrypt, DNS-01), identity and SSO (OIDC, MFA, claims and scope mapping), backup and recovery (RPO/RTO, restore testing, retention), DNS, secrets handling, and troubleshooting from logs.
