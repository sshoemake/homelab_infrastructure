# Home Assistant Remote Access Plan

This document tracks the staged setup for secure browser and iOS app access to the existing Home Assistant installation. The `ha` DNS record is public, but the active route remains LAN-restricted until the deliberate cutover.

## Current deployment

- Home Assistant runs on the Odroid M2 in Docker host-network mode.
- Its persistent configuration is `/home/odroid/homeassistant/config`, outside this repository.
- Local access is `http://192.168.0.112:8123`.
- Traefik already terminates HTTPS on the M2 and uses a Cloudflare DNS-01 challenge for Let's Encrypt certificates.
- The router currently forwards TCP 80 and 443 to `192.168.0.112`; the provided forwarding table shows no direct 8123 rule.
- The Home Assistant route is active on the M2 with a Traefik IP allowlist for `192.168.0.0/24`. Its checked-in template remains in `traefik/prepared/homeassistant.yml`.
- Cloudflare has a proxied CNAME `ha.sshoemake.com` to `sshoemake.com`; the zone's SSL/TLS mode is Full (strict).
- Home Assistant's HTTP settings are managed in Settings > System > Network. Trust X-Forwarded-For is enabled, and `172.20.0.2` is the trusted proxy reported in HA logs. IP banning is enabled with a five-attempt threshold; unlimited attempts is off.
- Internal validation passed: a request through Traefik returned HTTP 200, and browser login through `https://ha.sshoemake.com` succeeded using a temporary Mac hosts entry. That entry has been removed.
- `shoes` remains Local access only. The public hostname resolves through Cloudflare, but off-LAN requests are blocked by the active Traefik allowlist.

## Proposed design

Use `ha.sshoemake.com`, routed by Traefik over HTTPS to `http://192.168.0.112:8123`. Traefik should use the existing `websecure` entry point and `letsencrypt` certificate resolver. The route must support Home Assistant WebSockets for the browser interface and iOS app. Traefik supports WebSocket upgrades without a special middleware. The guarded route template is in `traefik/prepared/homeassistant.yml`; the public cutover template is `traefik/prepared/homeassistant-public.yml`. Both are outside Traefik's watched dynamic configuration directory.

The Home Assistant iOS app can use the same external HTTPS URL as a browser. Keep its internal URL set to `http://192.168.0.112:8123` so it uses the LAN address on the home network and its external URL when away.

Home Assistant must trust only the specific Traefik source address it sees. The address observed in the running system is `172.20.0.2`. If Traefik is recreated or its Docker network changes, verify this source again and update Home Assistant's trusted proxy entry if needed. Home Assistant 2026.8 and newer manage HTTP reverse-proxy and IP-ban settings in Settings > System > Network; do not add an `http:` block to `configuration.yaml` after migration.

## Rollout phases

1. **Internal design:** Complete. Hostname, DNS approach, router forwarding, LAN subnet, and account settings have been reviewed.
2. **Prepare and review:** Complete. The route template and LAN-only guard are in the repository.
3. **Commit:** Complete. The reviewed route and plan were committed and pushed; the M2 pulled them.
4. **Internal validation:** Complete. The route is active on the M2 with the `192.168.0.0/24` allowlist. A Home Assistant backup was verified, the proxy source `172.20.0.2` was added in HA's HTTP UI, a Traefik request returned HTTP 200, and browser login through the hostname succeeded using a temporary hosts entry. The hosts entry was removed.
5. **External-access preparation:** Complete. Traefik trusts forwarded client-IP headers only from Cloudflare's published IP ranges. The M2 restarted Traefik and retained local access. The origin certificates for `ha.sshoemake.com`, `sshoemake.com`, and `www.sshoemake.com` validated without bypassing TLS checks. Cloudflare is set to Full (strict), and the proxied `ha` CNAME exists.
6. **Guard verification:** From a cellular connection, request `https://ha.sshoemake.com` while the LAN-only middleware is still active. The request should be denied; this confirms DNS, Cloudflare, strict TLS, and the guard before cutover.
7. **External exposure:** During the deliberate cutover, replace the active guarded route with `traefik/prepared/homeassistant-public.yml` and turn off `Local access only` for the `shoes` owner account. Keep MFA and IP banning enabled. Leave the protected `Home Assistant Content` system user unchanged and local-only. Verify HTTPS, browser access, WebSockets, iOS app access, and client-IP logging from cellular data.
8. **Closeout:** Record the final settings and rollback steps. If validation fails, restore the guarded route and re-enable Local access only for `shoes`.

## Security and operational requirements

- Forward TCP 80 and 443 only to Traefik as required by the existing reverse-proxy setup; do not forward port 8123 directly.
- Confirm the M2 has a stable LAN address and that router forwarding targets it.
- Use a dedicated Cloudflare hostname. The DNS-01 certificate challenge does not depend on whether the record is Cloudflare-proxied or DNS-only.
- The intended DNS record is a proxied CNAME from `ha.sshoemake.com` to `sshoemake.com`. Cloudflare can proxy traffic when a hostname in the CNAME chain is proxied; explicitly set the `ha` record to proxied and verify its status. A genuinely DNS-only record would expose the home public IP and bypass Cloudflare's HTTP proxy protections.
- Keep Cloudflare API credentials and Traefik certificate storage out of Git, with restrictive file permissions and secure backups.
- Traefik's `websecure` entry point must trust Cloudflare forwarded headers only from Cloudflare's current published proxy IP ranges. Review and update the ranges from [Cloudflare IPv4](https://www.cloudflare.com/ips-v4) and [Cloudflare IPv6](https://www.cloudflare.com/ips-v6) as part of Traefik maintenance; never enable `forwardedHeaders.insecure` in production.
- Use a unique Home Assistant password and enable multi-factor authentication for accounts used remotely.
- The prepared route does not attach the generic `security-headers@file` middleware. This avoids applying its frame policy to Home Assistant without testing. Traefik's standard reverse-proxy handling preserves WebSocket upgrades.
- Verify the Home Assistant app on both Wi-Fi and cellular after external access is enabled.

## Decisions and live details to confirm

| Item | Proposed/default | Confirmation needed |
|---|---|---|
| External hostname | `ha.sshoemake.com` | Confirmed. |
| Cloudflare record | Proxied CNAME `ha` to `sshoemake.com` | Created and confirmed from the DNS table. |
| Cloudflare proxy mode | Proxied | Confirmed from the DNS table. |
| iOS internal URL | `http://192.168.0.112:8123` | Confirmed as the intended LAN URL. |
| Router forwarding | TCP 80 and 443 to `192.168.0.112`; no 8123 rule shown | Confirmed from the provided router table. |
| Traefik source seen by HA | `172.20.0.2` | Observed in the HA untrusted-proxy log and configured in the HTTP UI. |
| Home Assistant account security | MFA enabled for `shoes` | Enabled and verified by logging out and back in. No other human login accounts were identified. |
| Owner account remote login | `shoes` is currently Local access only | Keep local-only until the external route is ready; disable this restriction at external exposure. The protected system user remains local-only. |
| LAN CIDR for temporary route guard | `192.168.0.0/24` | Confirmed from the router's LAN subnet list. |
| Cloudflare SSL/TLS mode | Full (strict) | Confirmed; origin certificates validated for HA, apex, and www. |

## Out of scope for this design phase

The active M2 route remains protected by its LAN-only allowlist. The proxied DNS record exists, but the `shoes` owner remains Local access only and off-LAN requests are denied. Port 8123 is not forwarded. The route templates in `traefik/prepared/` are outside Traefik's watched directory; the M2 has a separate active copy in `traefik/dynamic/`.
