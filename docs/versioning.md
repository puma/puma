# How Puma versions releases

Puma uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html) to tell you what to expect when you upgrade. The [release notes](https://github.com/puma/puma/releases) explain observable changes and any action you need to take, even for a patch.

| Release | What can change |
| --- | --- |
| Patch | Bug fixes, including corrections to mandatory HTTP and Rack behavior and fixes for security vulnerabilities. |
| Minor | Compatible additions, new options and deprecations. We may also drop an environment under the [support policy](puma_support.md#what-does-supported-mean) or tighten security as described below. |
| Major | Incompatible changes to supported behavior, including removal of deprecated options and changes to defaults that can break existing deployments. |

## What you can rely on

Puma's public API includes HTTP behavior over the socket, the Rack environment and response lifecycle, and configuration through the DSL, command line, environment variables and hooks.

We haven't classified every Ruby class and method. Existing commitments stand, including the [public plugin API](plugins.md#server-wide-hooks). Ruby visibility alone doesn't establish a compatibility guarantee.

## HTTP and Rack

We may fix a violation of a **MUST** or **MUST NOT** in any release, even if an application depends on the violation. This includes equivalent mandatory language. Check which requirement applies to Puma. For example, [RFC 9112 §3.2](https://www.rfc-editor.org/rfc/rfc9112.html#section-3.2) requires a server to reject an HTTP/1.1 request with a missing `Host` field. An empty `Host` field can be valid.

If following a **SHOULD** or **SHOULD NOT** changes supported behavior visible to clients or Rack applications, we treat it as a breaking change. The same applies when switching between permitted alternatives would disrupt existing use.

We use [rack-proof](https://github.com/nateberkopec/rack-proof) to check conformance. When it allows several outcomes, check whether the previous behavior was already valid before classifying a change as a fix.

### Response headers Puma controls

For ordinary Rack responses, Puma controls connection persistence and message framing. Applications cannot rely on Puma honoring either of these headers, even if an earlier version did. Ignoring them is not a breaking change.

- **`Connection`** — Let Puma decide whether to reuse the connection. If Puma sends `close`, [it must close the connection](https://www.rfc-editor.org/rfc/rfc9112.html#section-9.6).
- **`Transfer-Encoding`** — Yield the body bytes and let Puma frame them. If you supply HTTP chunk sizes and delimiters, clients may see them as data.

This exception covers only these two response headers. Protocol upgrades and Rack hijacking have separate rules.

## Security

We may change observable behavior in a patch when necessary to fix a vulnerability under our [security policy](../governance/SECURITY.md).

We may ship hardening that breaks existing behavior in a **minor release** when we expect it to affect almost exclusively abusive traffic and the security benefit clearly outweighs the likely harm to legitimate users. A rare request can still be essential to every user of a particular client. Prefer a narrower change if it offers the same protection.

Hardening alone never justifies an incompatible patch. If the tradeoff is unclear, preserve compatibility, offer an opt-in or wait for a major release.
