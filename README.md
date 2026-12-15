# My Proxmox Homelab

A used office PC turned into a home server that runs our recipes and meal planning, backs itself up, and sits behind real HTTPS and single sign-on. I can reach it from anywhere, and none of it depends on a paid subscription.

I built it to learn. I work in cloud and identity for a living, and I wanted a place where I could break things, fix them, and understand the plumbing instead of just clicking through someone else's setup. This repo is the notes I wish I'd had at the start, written so you can follow along and build your own.

> **Status:** the core platform, photo library and offsite backups are done (Phases 1-7). The network upgrade is [waiting on parts](#waiting-on-parts), and more apps are on the [roadmap](#roadmap).

---

## Why I built this

**Learning.** Identity, backup and recovery, networking and virtualization are what I work with at my job. Doing them at home, on my own hardware, with nobody to blame but me, is the fastest way I know to actually understand them.

**Privacy.** I'd rather our recipes, meal plans, photos and eventually passwords live on a box in our apartment than in some company's cloud.

**No subscriptions.** Self-hosted apps replace a stack of paid services. The only recurring costs are an $11/year domain and a few cents a month for offsite backup storage.

**Access anywhere.** With Tailscale, it all works from my phone at the grocery store exactly like it does on the couch, and nothing is exposed to the public internet.

**A real problem to solve.** Every Sunday morning, right before we hit Walmart, Publix and Costco, we'd end up arguing over what we actually wanted to eat that week. It ate way too much time because neither of us knew. Now we plan meals together in **Tandoor** (a self-hosted recipe manager), build the shopping list from the plan, and walk into each store knowing what we need. Tandoor is the reason the rest of the lab exists, and it's the first thing we actually use every week.

---

## Architecture

```mermaid
flowchart TB
    subgraph Clients["Clients (on the tailnet)"]
        PC["PC / browser"]
        Phone["Phones (kitshn + Immich apps)"]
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
            subgraph IMM["VM 104: immich (OS disk on NVMe, 200 GB photo disk on HDD)"]
                Immich["Immich<br/>photos, video, search"]
                Restic["restic<br/>nightly 03:30"]
            end
            subgraph PBSVM["VM 102: Proxmox Backup Server"]
                Datastore[("Backup datastore<br/>2 TB on the 8 TB HDD")]
            end
        end
    end

    B2[("Backblaze B2<br/>encrypted offsite copy")]

    CF["Cloudflare DNS<br/>*.lab.yourdomain.com to tailnet IP"]

    PC --> TS
    Phone --> TS
    TS --> Traefik
    CF -. "name resolution" .-> PC
    Traefik -->|"HTTPS recipes.lab"| Tandoor
    Traefik -->|"HTTPS auth.lab"| Authentik
    Traefik -->|"HTTPS photos.lab"| Immich
    Tandoor -. "OIDC login" .-> Authentik
    APPS -->|"nightly backup 02:00"| Datastore
    EDGE --> Datastore
    IMM -->|"OS disk only"| Datastore
    Restic -->|"encrypted, nightly"| B2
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
| 9001 | Ubuntu 24.04 cloud-init **template** I clone everything from (v2, with the machine-ID fix) | 32 GB disk |
| 101 `docker-apps` | Docker host for Tandoor + PostgreSQL | 4 vCPU, 8 GB, 100 GB |
| 102 `pbs` | Proxmox Backup Server | 2 vCPU, 4 GB, 32 GB OS + 2 TB data |
| 103 `edge-identity` | Traefik + Authentik (+ Tailscale) | 2 vCPU, 4 GB, 40 GB |
| 104 `immich` | Immich photo library + nightly restic offsite backup | 4 vCPU, 6 GB, 40 GB OS + 200 GB photo disk |

---

## How I built it

Config for each step lives in [`configs/`](configs).

### Phase 1: Hypervisor and storage
Installed **Proxmox VE 9** on the SATA SSD with a static IP, added the NVMe as **LVM-thin** for VM disks, and the big HDD as directory storage. Then I checked the used drive with SMART before putting anything on it.

![Proxmox storage: local, local-lvm, nvme-vm, media and PBS backup storage](docs/01-proxmox-storage.png)
![SMART check showing stable reallocated sectors and zero pending](docs/02-smart-check.png)

### Phase 2: A VM template I can clone
Built an **Ubuntu 24.04 cloud-init template** with the QEMU guest agent baked in and my SSH key injected, with no password login. A new VM is now: clone, set a name and IP, boot, SSH in. One gotcha I hit later: clones inherit the template's `/etc/machine-id`, so I blank it before converting to a template (see [what went wrong](#things-that-went-wrong-and-what-i-learned)).

### Phase 3: Backups, and proving they work
A backup you've never restored is a hope, not a backup. So:

- **Proxmox Backup Server** runs in its own VM, with its datastore on the big HDD.
- The Proxmox host writes to it with a **least-privilege user** (`DatastoreBackup`), so a compromised host can't wipe the backups.
- Nightly job at 02:00 covers every VM except the big photo disk (that one is backed up offsite instead, see Phase 7). Prune keeps **7 daily / 4 weekly / 3 monthly**. Weekly garbage collection and verify jobs keep it healthy.
- **Restore test:** I restored VM 101 into a throwaway VM with its network disconnected (so it couldn't fight the original for an IP), confirmed it booted, then deleted it. Measured **recovery time about 2 minutes**, and at worst I lose **24 hours** of data.

![Restoring VM 101 from PBS to a new VM ID](docs/03-pbs-restore-test.png)
![PBS garbage collection (Sundays 03:00) and daily prune (7/4/3)](docs/04-pbs-prune-and-gc.png)
![PBS weekly verify job](docs/05-pbs-verify-job.png)

> Honest limitation: these backups live in the same box as the data. A fire or a power surge takes both. That's what Phase 7 fixes for the data I care about most.

### Phase 4: Real HTTPS, no scary browser warnings
- Registered a domain at Cloudflare and pointed `*.lab` at the server's **Tailscale IP**, which is private, so only my devices can reach it.
- **Traefik v3** gets a Let's Encrypt **wildcard certificate** using the **DNS-01** challenge, which proves I own the domain through DNS, so I don't have to open a single inbound port.
- The Cloudflare API token is scoped to DNS edits on one zone and handed to Traefik as a **Docker secret file**, never written in a compose file or committed.
- A Docker provider handles apps on the same VM and a file provider handles apps on other VMs (like Tandoor).

![Valid HTTPS certificate on a lab hostname, issued by Let's Encrypt](docs/07-https-padlock.png)

### Phase 5: One login for everything
**Authentik** is the identity provider, with MFA on the admin account, a separate everyday user, and a local break-glass admin in case SSO ever breaks. Tandoor signs in through it using OIDC. Local password login stays on as a fallback because the Android app (kitshn) needs it.

![Authentik login shown when signing in to Tandoor](docs/06-authentik-login.png)

### Phase 6: Our photos (Immich)
My girlfriend is on iPhone and I'm on Android, and we wanted one shared library without paying Google or Apple for more storage. **Immich** is a self-hosted photo app with phone apps for both.

- Its own VM (104), cloned from the template, with a **200 GB disk on the big HDD** for the library and the database on the fast NVMe OS disk. Static IP.
- Traefik routes `photos.lab.yourdomain.com` to it with the same wildcard cert as everything else. Still only reachable over Tailscale.
- Separate users for each of us, plus an admin account I only use for admin work. Photos belong to whoever uploads them, so I use my daily account on my phone.
- I brought in years of photos from two Google accounts with **Google Takeout** and **immich-go**, using an API key scoped to my own user. Search, face recognition and duplicate detection all run on the server, on CPU only.
- Immich's built-in nightly database dump (02:00, keeps 14) lands in the library folder, which is what gets backed up offsite.

### Phase 7: Offsite backup (restic to Backblaze B2)
Photos are the one thing here I can't recreate, and Phase 3's backups share a box with them. So the library also goes offsite.

- **restic** encrypts and deduplicates locally, then uploads to a **private Backblaze B2 bucket**. B2 only ever sees encrypted blobs. The bucket uses an application key scoped to that one bucket.
- Nightly at 03:30, after the database dump. Retention: 7 daily / 4 weekly / 6 monthly. Thumbnails and transcoded video are skipped because Immich can rebuild them.
- Cost is pennies a month. The first 10 GB is free, storage is billed by the byte-hour after that, and I set a daily spending cap so a mistake can't turn into a bill.
- **Tested, not assumed:** I restored a single photo straight from B2, and `restic check` passed with no errors.

Scripts and example files are in [`configs/restic`](configs/restic).

---

## Build your own

You'll need a Proxmox host, a domain on Cloudflare, and a free Tailscale account.

1. Install Proxmox VE and add your storage (Phase 1).
2. Build the cloud-init template, then clone VMs for your apps, PBS and the edge (Phase 2).
3. Install PBS, create the datastore and a least-privilege backup user, add it as storage in Proxmox, then schedule backup, prune, GC and verify (Phase 3).
4. On the edge VM: install Docker and Tailscale, copy [`configs/traefik`](configs/traefik), create `secrets/cf_api_token`, and `docker compose up -d`. Add a `*.lab` DNS record pointing at the VM's Tailscale IP (Phase 4).
5. Install Authentik from its official compose file and add [`compose.override.yml`](configs/authentik/compose.override.yml) to put it on the proxy network (Phase 5).
6. Deploy Tandoor from [`configs/tandoor`](configs/tandoor), add the OIDC settings, and create the provider and application in Authentik.
7. Clone a VM for Immich, add a second disk for the library, grab the official compose file from the Immich release page, and use [`configs/immich`](configs/immich) for the `.env` and Traefik route (Phase 6).
8. Create a Backblaze B2 bucket and a bucket-scoped key, set up [`configs/restic`](configs/restic), run one backup, **restore a file to prove it**, then schedule it with cron (Phase 7).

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
| A new VM got the same IP as another one | Clones share the template's `/etc/machine-id`, and the DHCP client ID is derived from it, so the router treated two VMs as one | Gave the new VM a static IP, then fixed the template: truncate `/etc/machine-id`, run `cloud-init clean`, and re-template. Proved it with a throwaway clone that got a different ID |
| Backblaze returned 403 "storage cap exceeded" during the first upload | New B2 accounts start with a tiny daily cap, and my library was bigger than it | Raised the cap in Caps & Alerts, and restic's built-in retry finished the job |
| My first restore test passed but proved nothing | I restored a folder that held almost no data (Immich keeps originals under `library/`, not `upload/`) | Checked folder sizes with `du`, then restored a real photo. Lesson: a passing restore only counts if you look at what came back |

The habit that fixed most of these: read the app's **actual log** instead of the vague error in the browser, and when SSO is involved, check what the identity provider is really sending (Authentik's provider **Preview** tab shows the exact claims).

---

## Security choices

- No port forwarding. Everything is reachable only through Tailscale.
- Secrets live in files or are typed at prompts on the server, never committed and never pasted into chats.
- Break-glass local admins on both Authentik and Tandoor, with unique passwords.
- Least-privilege backup user, and the backup server doesn't back itself up.
- Offsite backups are encrypted before they leave the house, using a bucket-scoped key, with a spending cap on the account.
- Immich uses separate daily and admin accounts, and the import tool's API key belongs to my daily user, not the admin.
- Real certificates instead of clicking through warnings.

---

## Waiting on parts

The next big step is replacing the ISP router setup with a proper network. The core gear is bought and on its way. I'm still picking up cables.

| Part | Status | What it's for |
|---|---|---|
| pfSense router | Bought, waiting on delivery | Firewall and router on its own subnet, with DHCP and VLANs |
| Aruba 2930F 8-port PoE+ managed switch (used) | Bought, waiting on delivery | VLANs, PoE for the access point, and hands-on practice with a real switch CLI |
| Ruckus R510 access point (used) | Bought, waiting on delivery | Wi-Fi, powered over PoE from the switch with no extra injector |
| Console cable (USB to RJ45) | Still to buy | Initial switch setup and password reset |
| Power cable for the switch | Still to buy | Standard IEC C13 cord |
| Ethernet patch cables | Still to buy | Wiring it all together |

**The plan once it all arrives:**

1. Put pfSense in front of everything on a new subnet, and move the Proxmox host and VMs over with fresh static IPs and DHCP reservations.
2. Make the Pi-hole the network-wide DNS (this waits on pfSense, because the Pi's address will change).
3. Configure the switch with VLANs: trusted devices, IoT, and guests.
4. Mount the AP, check whether it's on controller firmware, and convert it to standalone Ruckus Unleashed if needed.
5. Get my girlfriend's phone on Tailscale and onto the apps, since I'm reconfiguring the network anyway.

I'll write this up as Phase 8, with the mistakes included, when it's done.

---

## Roadmap

- [ ] pfSense router on its own subnet, then Pi-hole as network-wide DNS (parts bought, see above)
- [ ] Managed PoE switch and an access point, with VLANs (parts bought, see above)
- [x] Offsite backups (restic to Backblaze B2)
- [x] Immich for photos
- [ ] Put Immich behind Authentik SSO
- [ ] More apps behind Traefik and Authentik: Vaultwarden, Jellyfin
- [ ] Monitoring and alerts
- [ ] Keep tuning Tandoor: supermarket-specific shopping lists for Walmart, Publix and Costco, meal-plan templates

---

## What this covers

Virtualization (Proxmox/KVM), Linux administration, Docker and Compose, reverse proxying and certificates (Let's Encrypt, DNS-01), identity and SSO (OIDC, MFA, claims and scope mapping), backup and recovery (RPO/RTO, restore testing, retention, encrypted offsite backup with restic and S3-compatible object storage), cron scheduling, DHCP and machine-identity troubleshooting, DNS, secrets handling, and troubleshooting from logs.
