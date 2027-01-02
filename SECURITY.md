# Security policy

`vix` is a web framework that parses untrusted HTTP, terminates TLS, manages sessions and
serves files, so security reports are taken seriously.

## Supported versions

Security fixes are made for the latest released minor line (`0.7.x` while `0.7.0` is the current
release). Older versions are not patched; upgrade to the latest release before reporting an issue
that may already be fixed.

## Reporting a vulnerability

Do not open a public issue for a security problem. Use GitHub's private vulnerability reporting
on the repository's **Security** tab ("Report a vulnerability") so the report stays private
until a fix is available.

Include, when you can:

- the affected version and commit;
- a minimal reproducer or the exact request sequence;
- the impact you observed and the configuration needed (TLS, proxy, middleware, adapter);
- any suggested fix or mitigation.

Please avoid including real credentials, session cookies or production data in the report.

## Scope

Reports are in scope when the vulnerability is in this repository's code, for example:

- HTTP/1.1 or HTTP/2 parsing, request smuggling, framing or header handling;
- TLS configuration and certificate handling;
- routing, path normalization, static file serving or range handling;
- sessions, CSRF, auth middleware or cookie handling;
- request/response limits, streaming, WebSocket or SSE;
- memory safety, panics reachable from untrusted input, or a denial of service caused by a
  framework bug.

Out of scope: vulnerabilities in the V compiler or standard library (report those upstream),
misconfiguration of an application built with `vix`, missing application-level authorization,
and issues that require an already-compromised host or a malicious dependency the application
chose to add.

## Fix process

A confirmed report is fixed on `main`, covered by a regression test and recorded in
`CHANGELOG.md` with a new `SPECIFICATION.md` decision when behaviour changes. A release is cut
when the fix is ready; the advisory names the fixed version.
