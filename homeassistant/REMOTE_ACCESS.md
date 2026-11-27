# Home Assistant Remote Access Plan

This document describes a staged plan for adding secure browser and iOS app access to the existing Home Assistant installation. It is a design and rollout note; it does not enable external access.

## Current deployment

- Home Assistant runs on the Odroid M2 in Docker host-network mode.
- Its persistent configuration is `/home/odroid/homeassistant/config`, outside this repository.
- Local access is `http://192.168.0.112:8123`.
- Traefik already terminates HTTPS on the M2 and uses a Cloudflare DNS-01 challenge for Let's Encrypt certificates.
- The router currently forwards TCP 80 and 443 to `192.168.0.112`; the provided forwarding table shows no direct 8123 rule.

## Proposed design

Use `ha.sshoemake.com`, routed by Traefik over HTTPS to `http://192.168.0.112:8123`. Traefik should use the existing `websecure` entry point and `letsencrypt` certificate resolver. The route must support Home Assistant WebSockets for the browser interface and iOS app. Traefik supports WebSocket upgrades without a special middleware. The prepared route is in `traefik/prepared/homeassistant.yml`, outside Traefik's watched dynamic configuration directory, so it is not active.

The Home Assistant iOS app can use the same external HTTPS URL as a browser. Keep its internal URL set to `http://192.168.0.112:8123` so it uses the LAN address on the home network and its external URL when away.

Home Assistant must be configured to accept forwarded client details only from the specific source address or subnet it sees for Traefik. The source must be determined on the running host before setting `http: trusted_proxies`; it must not be guessed or broadly trust unrelated networks. The `http` configuration also needs `use_x_forwarded_for: true`.

The intended Home Assistant YAML, after the proxy address is observed, is:

```yaml
http:
  use_x_forwarded_for: true
  trusted_proxies:
    - <TRAEFIK_SOURCE_ADDRESS>
```

Replace the placeholder with the exact address reported by Home Assistant. If an `http:` section already exists, merge these keys into it rather than creating a duplicate section.

## Rollout phases

1. **Internal design:** Confirm the hostname, Cloudflare proxy mode, iOS internal URL preference, current router forwarding, and Traefik source address as seen by Home Assistant.
2. **Prepare and review:** Stage the Traefik route outside its watched dynamic directory and document deployment/rollback. Prepare the Home Assistant HTTP proxy settings separately because its configuration is outside Git. Review all changes before activation.
3. **Commit:** Commit the reviewed repository changes before enabling public routing.
4. **Internal validation:** The router's existing port forwards mean an active hostname route could be reached from the internet even if its DNS record is absent. The prepared route has a temporary Traefik IP allowlist for the confirmed LAN CIDR (`192.168.0.0/24`). Before activating it, verify that the router's WAN forwarding path cannot bypass the guard. Back up Home Assistant configuration, activate the guarded route, and make a request through it from the LAN. Read the untrusted-proxy log entry to identify Traefik's source address; then add `use_x_forwarded_for` and that exact `trusted_proxies` value, restart Home Assistant, and verify local and proxied access. Remove the LAN-only middleware only during the external-exposure phase.
5. **External exposure:** Enable the dedicated DNS record and the required router forwarding to Traefik. Turn off `Local access only` for the `shoes` owner account so it can sign in remotely; keep MFA enabled. Leave the protected `Home Assistant Content` system user unchanged and local-only. Verify HTTPS from cellular data, browser access, WebSockets, iOS app access, and service logs.
6. **Closeout:** Record the final settings and rollback steps. If validation fails, disable the external route and revert the route and proxy settings.

## Security and operational requirements

- Forward TCP 80 and 443 only to Traefik as required by the existing reverse-proxy setup; do not forward port 8123 directly.
- Confirm the M2 has a stable LAN address and that router forwarding targets it.
- Use a dedicated Cloudflare hostname. The DNS-01 certificate challenge does not depend on whether the record is Cloudflare-proxied or DNS-only.
- The intended DNS record is a CNAME from `ha.sshoemake.com` to `sshoemake.com`. Since the apex record is proxied, Cloudflare can proxy traffic for a hostname in the CNAME chain as well; verify the effective behavior and record status when creating it. A DNS-only record exposes the home public IP and bypasses Cloudflare's HTTP proxy protections.
- Keep Cloudflare API credentials and Traefik certificate storage out of Git, with restrictive file permissions and secure backups.
- Use a unique Home Assistant password and enable multi-factor authentication for accounts used remotely.
- The prepared route does not attach the generic `security-headers@file` middleware. This avoids applying its frame policy to Home Assistant without testing. Traefik's standard reverse-proxy handling preserves WebSocket upgrades.
- Verify the Home Assistant app on both Wi-Fi and cellular after external access is enabled.

## Decisions and live details to confirm

| Item | Proposed/default | Confirmation needed |
|---|---|---|
| External hostname | `ha.sshoemake.com` | Confirmed. |
| Cloudflare record | CNAME `ha` to `sshoemake.com` | Agreed in principle; proxy behavior should be verified because the target is proxied. |
| Cloudflare proxy mode | Proxied through the apex CNAME chain | Recommended to retain Cloudflare's HTTP proxy protections; verify effective status when the record is created. |
| iOS internal URL | `http://192.168.0.112:8123` | Confirmed as the intended LAN URL. |
| Router forwarding | TCP 80 and 443 to `192.168.0.112`; no 8123 rule shown | Confirmed from the provided router table. |
| Traefik source seen by HA | Undetermined | Must be observed on the running host before setting `trusted_proxies`. |
| Home Assistant account security | MFA enabled for user's account | Enabled and verified by logging out and back in; review any other HA users intended for remote access. |
| Owner account remote login | `shoes` is currently Local access only | Keep local-only until the external route is ready; disable this restriction at external exposure. The protected system user remains local-only. |
| LAN CIDR for temporary route guard | `192.168.0.0/24` | Confirmed from the router's LAN subnet list. |
| Cloudflare SSL/TLS mode | Full | Current mode confirmed. Switch to Full (strict) after Traefik has issued a valid Let's Encrypt certificate for `ha.sshoemake.com`. |

## Out of scope for this design phase

No DNS record, router rule, active Traefik route, Home Assistant configuration, or live system setting is changed by this plan. The route file under `traefik/prepared/` is inactive because Traefik mounts only `traefik/dynamic/`. Promotion to the watched directory belongs to the controlled deployment phase.
