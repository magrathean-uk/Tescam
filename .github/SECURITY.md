# Security Policy

## Reporting a vulnerability

Do not open a public issue, discussion or pull request for a suspected vulnerability.

Send a report to `contact@magrathean.uk` with the subject `SECURITY: Tescam`. Do not publish credentials, private keys, database dumps, signing certificates, personal recordings, or exploit details.

Include the affected version or commit, platform, reproduction steps, impact, and redacted evidence. This policy does not state a response-time commitment.

## System and scope

This policy covers the native macOS, iPhone, and iPad app, the Python CLI, and repository-maintained build and release support. Relevant findings include unauthorized access to selected files, exposure of recordings or parsed telemetry, unsafe handling of malformed media or telemetry, unintended disclosure through logs or exports, and an unexpected external communication or telemetry path.

The app processes user-selected dashcam recordings. On macOS it uses security-scoped bookmarks to restore selected folders. The privacy manifest declares no tracking. It declares the anonymous usage counts and crash reports sent to our own servers (Product Interaction, Crash Data, Performance Data and Other Diagnostic Data), none linked to the user. It declares use of UserDefaults, file timestamps, disk space, and boot-time APIs. iPad exports are written to app temporary storage before a user chooses a share destination.

Telemetry may include location and vehicle data. Telemetry engraving is off by default, and exports or shares can still disclose data that the user elects to include.

## Security properties

- Access to recordings and export destinations must remain limited to user-authorized paths and platform sandbox permissions.
- Corrupt or malformed input must not cause an unsafe file operation or disclose data.
- Local logs stay on the device and redact user-controlled text.
- The app sends only the anonymous usage counts and crash reports that the privacy manifest declares. They must not carry footage, file names, recording places or recording times. Any further data or destination requires focused review.
- A change to external network behavior, privacy declarations, entitlement scope, export sharing, or persisted bookmark handling requires focused review.

## Scope & Safe Harbour

MAGRATHEAN UK LTD will not pursue a good-faith researcher for security disclosures that:
- Target non-production test systems or researcher-owned environments;
- Avoid persistence, destructive changes, denial of service, and access to personal or customer data;
- Report promptly and permit reasonable time for remediation;
- Do not condition non-disclosure on financial compensation.

We recognise good-faith security research only against your own installation of Tescam. Testing anyone else's system, account or data, or a third-party service, is not authorised by this policy and is not covered by it.

## Excluded Conduct

No safe harbour covers phishing, credential stuffing, accessing private production infrastructure, large-scale scanning, denial of service, or unlawful conduct.

## Limitations

This document describes repository policy, not a security audit or a guarantee about user-provided recordings, operating-system services, or destinations chosen through a share sheet. Your responsibility for recordings is set out in the [legal overview](../docs/legal/overview.md) and the [Tescam terms](https://magrathean.uk/solutions/tescam/terms/).
