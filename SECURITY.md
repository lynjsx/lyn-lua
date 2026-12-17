# Security policy

## Reporting a vulnerability

Please report security problems privately, not in a public issue or pull request.

Use GitHub's private vulnerability reporting for this repository:
**Security** tab of [lynjsx/lyn-lua](https://github.com/lynjsx/lyn-lua/security) > **Report a vulnerability**.

Include what you found, the affected version or commit, and steps or a small `.lynl` app that reproduces it.
We aim to acknowledge a report within 3 working days and to agree on a disclosure date with you once a fix is
ready.

## Supported versions

Lyn Lua is pre-1.0. Security fixes go into the latest release and the `main` branch only.

| Version | Supported |
|---------|-----------|
| latest 0.x release, `main` | Yes |
| older releases | No: upgrade to the latest release |

## Scope

In scope: the framework (`lua/lyn/**`), the browser runtime (`runtime/*.js`, `runtime/dist`), the `lynlua` CLI,
Lyn Studio and Lyn Admin. Apps built with Lyn Lua, and vulnerabilities that need a misconfiguration the
documentation warns against (for example running `app:hot()` or `app:studio()` on a public host), are out of scope.

The hardening baseline this port follows, with its behaviour changes and upgrade notes, is in
[feedback/hardening-baseline.md](feedback/hardening-baseline.md),
[feedback/hardening-round2.md](feedback/hardening-round2.md) and
[feedback/hardening-round3.md](feedback/hardening-round3.md).
