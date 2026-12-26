# Logging rules

The operation log (`OperationLog`, stored in `operations.log` in the app data folder) records what ran, when, and the result. It has a read API (newest first) for the log viewer that `controller-ui` will add; there is no viewer yet. It is capped at 1,000,000 bytes: when full, the oldest whole entries are dropped first.

## Never log secrets (R9.3)

Passwords and authorization headers must never reach the log, an error message or an exported file.

- Do not pass passwords, request or response headers, or request bodies to `OperationLog.add`.
- Do not pass a URL that contains user info (`https://user:pass@host`). Log the URL without it.
- Log the method, the URL, the status code and the error type. Put the details in `fields` as short strings.
- Exceptions thrown by `RemoteStorage` and `FolderAccess` carry plain messages only. Keep it that way: never put a header, a password or a full request in `StorageException.message`.
- Passwords live only in `SecretStore`. The `Remote` model has no password field.

## Safety net

`OperationLog.add` redacts before it writes, using `redact` in `lib/domain/operation_log.dart`:

- values of fields whose key contains `pass`, `auth`, `cookie`, `token`, `secret`, `credential` or `api key` are replaced by `[REDACTED]`;
- `Authorization`, `Proxy-Authorization`, `Cookie` and `Set-Cookie` header text, `Bearer` tokens and `Basic` credentials are replaced;
- `user:password@` in URLs is replaced;
- `password=value`, `token=value`, `secret=value` and `api_key=value` pairs in text are replaced.

Redaction runs before any shortening, so cutting a long value can never expose a secret. A bare `Basic` credential shorter than 8 characters outside an `Authorization:` header is not redacted, because the pattern would also hit ordinary text such as "Basic settings".

This is a second line of defense. Pattern matching cannot catch every secret, so the rules above come first.

The same redacted text goes to the debug console. Nothing is printed unredacted. Use the log, not `print`: the `avoid_print` lint is on.

Use `redactText` for any error text shown to the user or exported.
