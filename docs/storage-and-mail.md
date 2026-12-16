# Storage (LocalDisk & S3/R2 SigV4) & Mailer

## File Uploads & Storage

- `lyn.storage.local_disk`: path-traversal and symlink-safe local file storage with signed HMAC temporary URLs.
- `lyn.storage.s3_disk`: pure-Lua **AWS Signature Version 4** client compatible with Amazon S3, Cloudflare R2, and MinIO — zero external SDKs.
- `lyn.http.uploaded_file`: multipart upload parsing with size, extension, and MIME validation.

## RFC 5322 Mailer (`lyn.mail.mailer`)

Send plain-text, HTML, or compiled `.lynl` component emails via:
- `smtp` (pure-Lua TCP SMTP transport)
- `resend`, `postmark`, `mailgun` (HTTP API transports)
- `log`, `array` (testing), and `queue` (deferred async delivery via `lyn.queue.queue`)
