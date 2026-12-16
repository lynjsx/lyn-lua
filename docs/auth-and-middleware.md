# Auth, Sessions, OAuth 2.0 PKCE & Middleware

Lyn Lua ships pure-Lua cryptography (`lyn.util.crypto`: SHA-256, SHA-1, HMAC-SHA256, PBKDF2, HS256 JWT, Base64URL) with zero external packages:

- **`lyn.auth.auth`**: password hashing/verification, Bearer tokens with `lyn.auth.token_revocations`, and gate authorization integrated with `lyn.permissions`.
- **`lyn.auth.session`**: HMAC-signed `HttpOnly; SameSite=Lax` cookie sessions and dev-only account impersonation inside Lyn Studio.
- **`lyn.auth.oauth`**: OAuth 2.0 PKCE (`S256`) state/verifier flow for GitHub, Google, Discord, and custom OIDC providers.
- **`lyn.auth.rate_limiter`**, **`lyn.http.cors`**, **`lyn.http.security_headers`**, and **`lyn.http.outbound`** (SSRF-guarded outbound HTTP).
