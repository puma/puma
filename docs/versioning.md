# How Puma versions releases

Puma uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html) to tell you what we think the compatibility of each release is. The [release notes](https://github.com/puma/puma/releases), when necessary, contain an explicit breaking changes section.

## What is "public" in Puma?

Normally in SemVer, a "breaking change" only happens when you change the _public_ API.

Puma's public API includes HTTP behavior over the socket, the Rack environment and response lifecycle, and configuration through the DSL, command line, environment variables and hooks. It also includes our public plugin API.

However, over the years a number of other Ruby classes have been used by external callers (particularly Server). We're going to work on clarifying these APIs in the future, but for now will treat any API that shows extensive use in the wider ecosystem (as discovered through, e.g. a Github code search) as public.

## HTTP and Rack

We may fix a violation of a **MUST** or **MUST NOT** in any release, even if an application depends on the violation.

If following a **SHOULD** or **SHOULD NOT** changes supported behavior visible to clients or Rack applications, we treat it as a breaking change. The same applies when switching between permitted alternatives would disrupt existing use.

We use [rack-proof](https://github.com/nateberkopec/rack-proof) to check conformance.

### Response headers Puma controls

Your Rack application may not emit the following HTTP headers. These headers control framing and connection persistence, which we judge to be Puma's concern, not yours.

- **`Connection`** — Puma decides whether to reuse the connection. If Puma sends `close`, [it must close the connection](https://www.rfc-editor.org/rfc/rfc9112.html#section-9.6).
- **`Transfer-Encoding`** — Yield the body bytes and let Puma frame them. If you supply HTTP chunk sizes and delimiters, clients may see them as data.

## Security

We may change observable behavior in a patch when necessary to fix a vulnerability under our [security policy](../governance/SECURITY.md).

We may ship hardening that breaks existing behavior in a **minor release** when we expect it to affect almost exclusively abusive traffic and the security benefit clearly outweighs the likely harm to legitimate users.
