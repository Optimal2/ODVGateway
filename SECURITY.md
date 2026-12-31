# Security Policy

ODVGateway is a companion gateway for OpenDocViewer. It is intended to be
deployable as a standalone ASP.NET Core/IIS application and as an
OpenModulePlatform artifact.

Security issues should be reported privately before public disclosure.

## Supported Versions

**ODVGateway v0.2.0** is the current supported release and the recommended
deployment target. The OMP artifact version built from the same source at the
time of the release is `0.1.112` (`odvgateway-web` in `omp-components.json`), which still reports application version 0.1.46; the first artifact that carries application version 0.2.0 is `0.1.113`, bumped from the post-release commit. The
two lines are deliberately independent and are not forced to match. Read each version out of
its source file — `Directory.Build.props` for the application version and
`omp-components.json` for the OMP artifact.

Official releases are tagged `vX.Y.Z` and published with a
`ODVGateway-vX.Y.Z.zip` archive containing the framework-dependent publish
output. The version they report is `<Version>` in `Directory.Build.props`, which
is deliberately separate from the OMP artifact version in `omp-components.json`;
neither is forced to match the other.

v0.1.39 is the first official release. Earlier `0.1.x` builds existed only as OMP
artifacts and were never published as installable releases; deployments running
them should move to v0.1.39, which carries the same application code plus the
test-standard and dependency updates listed below.

| Version | Security support | Notes |
| --- | --- | --- |
| 0.2.0 | :white_check_mark: | Current recommended release and only supported baseline |
| 0.1.46 | :x: | Superseded by v0.2.0: WebClient fetches without a cookie jar and with every redirect checked, server-side fetches only from a declared host identity, a handoff allow-list that fails closed when no entry is valid, `/prep` limit under IIS in-process |
| 0.1.45 | :x: | Superseded by v0.1.46: JPEG XL and AVIF sources, `/prep` bodies accepted up to `maxPrepBodyBytes`, source packs that survive a failing source, opt-in reverse proxy support, relative client file paths rejected before resolution |
| 0.1.44 | :x: | Superseded by v0.1.45: server-side signature validation and its worker removed (the viewer checks signatures itself), default CSP permits `'wasm-unsafe-eval'` for the viewer's opt-in OCR, a viewer request racing its `/prep` waits for it |
| 0.1.43 | :x: | Superseded by v0.1.44: server-side PDF signature validation (off by default, isolated worker process), startup warning for a disabled bundle handoff, release SBOM, themed status pages, build output reproducible across checkout paths |
| 0.1.42 | :x: | Superseded by v0.1.43: the default Content-Security-Policy no longer blocks the viewer's PDF print path or its PDF worker |
| 0.1.41 | :x: | Superseded by v0.1.42: the handoff redirect keeps the WebClient initiator visible, so `allowedInitiatorUrls` works with the default bundle handoff |
| 0.1.40 | :x: | Superseded by v0.1.41: real `/health` and error status codes, reproducible assemblies, refreshed test baseline |
| 0.1.39 | :x: | Superseded by v0.1.40 release-process hardening |
| <= 0.1.38 | :x: | OMP-artifact-only builds with no published release; upgrade to v0.1.39 |
| < 0.1.0 | :x: | Not supported |

## Recent release context

The most recent releases are listed below for operational context. Only v0.2.0
is supported.

### ODVGateway v0.2.0
Changes since v0.1.46:

- No CVE is assigned. The first three items close weaknesses in v0.1.46 and earlier; upgrade to get them.
- The HTTP client that fetches sources from WebClient keeps no cookie jar (`UseCookies = false`). Earlier versions used the default handler, which stores `Set-Cookie` responses in one container shared by all sessions, so a cookie set by WebClient for one session could be sent with another session's fetch.
- Redirects from WebClient are followed by the gateway instead of the HTTP handler, at most 5 hops. Each hop is checked against `webClientSourceFallback.requireSameHost` / `allowedHosts` before the session `Cookie` header is attached, and a redirect from HTTPS to HTTP is refused. Earlier versions followed redirects automatically.
- `webClientHandoff.allowedInitiatorUrls` fails closed when entries are configured but none can be parsed (wildcards, non-http(s) schemes, malformed scheme prefixes). Earlier versions treated such a list as empty and accepted every initiator.
- Server-side fetches require a declared host identity: `webClientSourceFallback.publicOrigin`, an exact top-level `AllowedHosts` name on the arrival port, the listener's own IP literal and port, or a `webClientSourceFallback.allowedHosts` entry. A request `Host` header, a DNS answer, a wildcard `AllowedHosts` entry or a forwarded `Host` alone is not enough. This is a behaviour change that needs a configuration check; see the upgrade guidance in `release-notes/v0.2.0.md`.
- The `500` error response keeps `X-Correlation-ID` and the security headers. A `/prep` body above `maxPrepBodyBytes` answers `413`, and the limit also applies under IIS in-process.
- No runtime dependency changed (NLog.Web.AspNetCore 6.3.0). No known vulnerable packages at the time of the release; the release carries a CycloneDX SBOM.

### ODVGateway v0.1.46
Changes since v0.1.45:

- No vulnerability is fixed in this release. The changes below tighten existing behaviour.
- A relative client file path is rejected before it is resolved against `trustedSourceRoots`. Earlier versions resolved it first and then applied the root check; the check itself is unchanged. This matters only when `trustClientFilePath` is enabled.
- Forwarded headers stay ignored by default. The new `forwardedProxy` setting trusts `X-Forwarded-For`, `X-Forwarded-Host` and `X-Forwarded-Proto` only from the exact proxy IP addresses in `forwardedProxy.knownProxies`, one hop, with no implicit loopback or network trust; enabling it without a valid address fails startup. Enabling it changes the scheme, host and remote address used for `bundleUrl`, same-host checks and relative initiator entries, so list only the directly connected proxies.
- Status pages carry `Vary: Cookie` and `Cache-Control: no-store`, and `odv.config.js` and `odv.site.config.js` are served `no-store`. A refused direct-file open answers `403` instead of `500`, and a rejected hand-over logs the refused initiator.
- `/prep` bodies are accepted up to `maxPrepBodyBytes` (50 MiB as shipped) because Kestrel and the shipped IIS `web.config` now follow that limit; the gateway's own limit is unchanged. Remote fetches from `/source` and `/source-pack` share one concurrency cap, and a source pack reports a failing or truncated source as an error frame.
- JPEG XL and AVIF sources are passed through unchanged with their MIME types; decoding happens in OpenDocViewer. The unused inline-source modes ship disabled.
- NLog.Web.AspNetCore 6.3.0. No known vulnerable packages at the time of the release; the release carries a CycloneDX SBOM.

### ODVGateway v0.1.45
Changes since v0.1.44:

- Server-side PDF signature validation, the `/signatures/{sessionKey}/{fileIndex}` endpoint, its isolated worker process and the PdfPig and System.Security.Cryptography.Pkcs runtime dependencies are removed, which removes their attack surface; OpenDocViewer v2.12.0 checks signature integrity in the browser and makes no signature request. A legacy `signatures` section is ignored and the retired `--signature-worker` argument starts the normal web host.
- The default Content-Security-Policy (when `contentSecurityPolicy` is `null`) allows `'wasm-unsafe-eval'` in `script-src` for the viewer's opt-in OCR and pdf.js decoders. It permits WebAssembly compilation only: JavaScript `eval`/`new Function` stay blocked and no script origin is added; the bootstrap and style permissions are unchanged. Explicit site policies override the whole default and must include the token if OCR is enabled; the viewer's own HTML meta CSP must permit WebAssembly as well.
- A viewer request that arrives before its `/prep` has been stored waits up to `prepHandoffWaitMilliseconds` (default 5000, capped at 30000) for it; the session lookup and its authorization are unchanged.
- CodeQL findings were resolved (disposal of locals, exact P/Invoke entry points, shadowed parameters, a drained truncated stream), checkout line endings are pinned for reproducible artifacts, and the release still carries a CycloneDX SBOM.

### ODVGateway v0.1.44
Changes since v0.1.43:

- v0.1.44 added server-side PDF signature validation. (Later change, not part of v0.1.44: that feature has since been removed from the current gateway; OpenDocViewer checks PDF signature integrity in the browser instead. The current gateway has no `/signatures/...` endpoint and ignores a legacy `ODVGateway:signatures` configuration section.)
- v0.1.44 shipped PdfPig 0.1.16 and System.Security.Cryptography.Pkcs 10.0.13. The Pkcs update fixed CVE-2026-84008 and CVE-2026-70162 in 10.0.12, which interim OMP artifacts 0.1.57–0.1.72 carried. (Later change, not part of v0.1.44: the current gateway ships neither PdfPig nor Pkcs.) NLog.Web.AspNetCore 6.2.2 remains.
- With `useBundleUrlHandoff: false` startup now logs a warning: without the `?bundleUrl=` redirect, OpenDocViewer inside the WebClient page prefers the host page's own payload and can bypass the prepared gateway session and its source-pack transport, fetching every source directly from WebClient. The warning adds a note when `webClientHandoff.allowedInitiatorUrls` is set, because that marks a WebClient handoff deployment.
- Status and error pages follow the shared OMP light/dark theme with hardened theme-cookie parsing and no added script or Content-Security-Policy change. A proxied `/source` response without `Content-Length` is checked against `maxSourceProxyBytes` in full before a success status is sent (an oversized body returns 502); bodies above 64 KiB are buffered in `ASPNETCORE_TEMP` or the process temp directory and removed when the request ends. The build maps the checkout directory out of the compiled output, so the OMP artifact is reproducible across checkout paths. No known vulnerable packages (`dotnet list package --vulnerable --include-transitive`).
- v0.1.44 is the first release with a CycloneDX SBOM attached (`ODVGateway-sbom-v0.1.44.cdx.json`); see "EU Cyber Resilience Act" below.

### ODVGateway v0.1.43
Changes since v0.1.42:

- The default `Content-Security-Policy` carries an explicit `frame-src 'self' blob:` and `connect-src 'self' blob:`. Without them the hidden blob-PDF print frame fell back to `default-src 'self'` and was blocked (printing hung at 100 %), and the viewer's external PDF worker degraded silently to the main thread. Deployments that override `contentSecurityPolicy` need the same two `blob:` sources, and any IIS-level CSP header must be removed or aligned, because the browser enforces the intersection of two CSP headers.
- NLog.Web.AspNetCore 6.2.1; .NET SDK pin 10.0.400; tests on xunit.v3 4.0.1 and Microsoft.NET.Test.Sdk 18.10.1; CI and CodeQL workflow actions on their latest majors. No known vulnerable packages (`dotnet list package --vulnerable --include-transitive`).

### ODVGateway v0.1.42
Changes since v0.1.41:

- The `?sessiondata=` to `?bundleUrl=` redirect carries `Referrer-Policy: strict-origin-when-cross-origin` instead of the blanket `no-referrer`, so the browser keeps sending the WebClient initiator on the follow-up request and the handoff guard accepts the gateway's own redirect. Until this fix, `webClientHandoff.allowedInitiatorUrls` could only be used together with `useBundleUrlHandoff: false`, and operators were tempted to loosen the guard instead.

### ODVGateway v0.1.41
Changes since v0.1.40:

- `/health` and the error pages return the HTTP status they describe (503 for an unavailable viewer, 4xx for rejected input) instead of 200 with an error body, so monitoring and load balancers see failures; the renderer's 503 paths are test-covered.
- The git commit is kept out of the assembly bytes, so a rebuild of unchanged source produces byte-identical binaries and an OMP artifact cannot change content under one version.
- NLog.Web.AspNetCore 6.2.0; test infrastructure on Microsoft.NET.Test.Sdk 18.10.0, xunit.runner.visualstudio 4.0.0, Microsoft.AspNetCore.Mvc.Testing 10.0.12.
- Canonical component-version validator with lockstep, payload and shared-script drift checks; hardened smoke test and local CI gate.

### ODVGateway v0.1.40
Hardening of the release process after an independent review; runtime behaviour
unchanged. The gate now runs the unit tests, the release refuses a detached HEAD,
a non-main branch, a missing upstream and a stale local main, and existing tags
are checked on origin as well as locally.

### ODVGateway v0.1.39
First official release. Changes since the 0.1.38 artifact:

- Adopted the shared test standard: xUnit tests emit TRX everywhere, and the release workflow runs them rather than assuming they were run locally.
- Updated the test infrastructure baseline (Microsoft.NET.Test.Sdk 18.8.1, xunit.runner.visualstudio 3.1.5).
- Corrected the documented test command and added a "Running tests" section; the local CI help text no longer describes this public repository as private.
- Added the release process itself: an official version in `Directory.Build.props`, a publishing release helper, and a tag-triggered workflow that attaches the deployable archive.

## Known limitations

The current gateway does not perform server-side PDF signature validation.
OpenDocViewer checks PDF signature integrity in the browser. The gateway has no
`/signatures/...` endpoint and ignores a legacy `ODVGateway:signatures` section
left in an upgraded site's configuration.

## Reporting a Vulnerability

Report vulnerabilities privately before any public disclosure. The
maintainers can be reached by either of these channels:

- e-mail: **dev@optimal2.se** (the address under the LICENSE holder
  [Optimal2](https://github.com/Optimal2))
- GitHub private vulnerability reporting — the **Report a vulnerability**
  button on the repository's **Security** tab on GitHub. This repository
  has GitHub's private vulnerability reporting enabled.

Please report the issue before opening a public GitHub issue, a public
discussion, or a pull request that demonstrates the problem. If both
channels can reach the maintainers, prefer the one that lets you share
proof-of-concept material without exposing it publicly.

Please include, when possible:

- a clear description of the issue
- affected endpoints, settings, and versions
- reproduction steps or a proof of concept
- impact assessment
- any suggested remediation

## Security Model

ODVGateway intentionally does not require OpenModulePlatform authentication.
It must also be usable outside OpenModulePlatform, together with a host
application that prepares OpenDocViewer sessions.

Production deployments should therefore protect the gateway through explicit
handoff and source-access configuration:

- set `openDocViewerDistPath` explicitly and enable
  `requireExplicitOpenDocViewerDistPath`
- set the top-level ASP.NET Core `AllowedHosts` value to the gateway's public
  host names instead of leaving the development default (`localhost;127.0.0.1`)
- configure `webClientHandoff.allowedInitiatorUrls` so only trusted handoff
  pages can initialize sessions. An empty list still accepts every initiator;
  entries that cannot be parsed (for example `*.example.se` or `*`) are ignored
  and logged. An entry containing `://` is parsed only as an absolute URL and
  must be an http(s) URI with a plausible host (no `*`, whitespace,
  `/ \ @ ? #`, and a recognised host-name type): `https://*.example.se`,
  non-http(s) schemes and a bare scheme such as `https://` are invalid, and the
  host-only fallback never applies to them. Entries naming a URI scheme
  (a letter followed by letters, digits, `+`, `-` or `.`) with
  a single slash or none (for example `https:/x.se` or `ftp:/x.se`) are
  likewise invalid, as are entries naming `http`/`https` with a port digit
  (for example `http:80` or `https:443`); the host-only fallback applies only
  to other names followed by a digit, so `host:port` entries such as
  `host:8080` stay valid. If every configured entry is
  unparseable the guard fails closed and refuses every handoff instead of
  accepting all initiators.
  Startup logs a warning naming the invalid entries and says every handoff will
  be refused when the list fails closed; `/health` reports the valid entry count
  (`webClientHandoff.allowedInitiatorCount`), `invalidInitiatorCount` and
  `initiatorListFailsClosed` without exposing the entry texts
- keep `webClientHandoff.allowMissingInitiatorHeaders` disabled unless another
  trusted boundary already protects the gateway
- keep `trustClientFilePath` disabled unless the gateway runs inside the same
  trust boundary as the supplied file paths
- when `trustClientFilePath` is enabled, configure `trustedSourceRoots` with
  the smallest practical set of absolute local or UNC roots; relative client
  paths are rejected rather than resolved against the gateway working directory
- redact the `sessiondata` query parameter from host, reverse-proxy and other
  surrounding access logs. It is unencrypted Base64/Base64URL JSON containing
  `sessionId` and `aspxAuth`; the gateway itself does not log the token, but
  external query-string logging can expose it. Any contract replacement must
  be designed and rolled out together with the host application
- leave `forwardedProxy.enabled` off unless the gateway is behind a reverse
  proxy that supplies forwarded headers. When enabling it, configure
  `forwardedProxy.knownProxies` with only the exact IP addresses of the directly
  connected trusted proxies; no networks are trusted implicitly
- keep `exposeOpenDocViewerDistPathInHealth` disabled in production unless a
  trusted monitor explicitly needs the literal filesystem path
- review startup warnings about an empty or partly/all-invalid
  `webClientHandoff.allowedInitiatorUrls` list or enabled
  `webClientHandoff.allowMissingInitiatorHeaders`; the empty list and the
  missing-header switch are intended for development or compatibility
  scenarios, and an all-invalid list blocks every handoff
- keep source proxy and source-pack byte limits aligned with the deployment's
  expected maximum source-file size
- outbound WebClient fetches (`/source` proxy and source pack) use an HTTP
  client with no cookie jar (`UseCookies = false`) and no automatic redirects.
  Redirects are followed manually, at most 5 hops, and every hop is checked
  against `webClientSourceFallback.requireSameHost` / `allowedHosts` before the
  per-session `Cookie` header is attached; a cross-host redirect is refused
  (`502` on `/source`, an `ok:false` frame in a source pack), as is a redirect
  from HTTPS to HTTP. The same-host rule requires the target to match the
  request's scheme, host and effective port, and additionally requires that
  host to be identified server-side. With
  `webClientSourceFallback.publicOrigin` set, the target must equal that exact
  origin. Without it, a request that arrived from a
  `forwardedProxy.knownProxies` address is refused; any other request must
  target the arrival port (`Connection.LocalPort`), and its host must equal an
  exact top-level `AllowedHosts` entry or, when `AllowedHosts` accepts any
  host, be an IP literal equal to the connection's local address. Wildcard
  `AllowedHosts` entries and DNS answers do not identify the gateway. A
  `webClientSourceFallback.allowedHosts` entry allows its target independently
  of the request host, so list only WebClient hosts there. Fallback URLs
  handed only to the browser use the earlier host comparison; every
  server-side fetch re-checks the full rule.
- the `/prep` body limit under IIS in-process follows `maxPrepBodyBytes`
  through `IISServerOptions.MaxRequestBodySize`, matching Kestrel and
  `FormOptions`; bodies above the limit answer `413` instead of an internal
  error. Keep the shipped `maxAllowedContentLength` in `web.config` aligned with
  the same value
- verify that baseline response headers (`X-Frame-Options`,
  `X-Content-Type-Options`, `X-Robots-Tag`, and `Content-Security-Policy`)
  are emitted by the host reverse proxy or by the gateway's Kestrel middleware
- verify that `Referrer-Policy` is emitted by the gateway ALONE: never add it in
  `web.config`, `applicationHost.config`, URL Rewrite outbound rules, or the
  reverse proxy. Browsers honour the last value, and any extra `no-referrer`
  overrides the `strict-origin-when-cross-origin` the gateway sets on the
  `?sessiondata=` to `?bundleUrl=` redirect, which breaks the initiator
  allowlist. Check the redirect itself, not `/health`: `curl -sD - -o NUL
  "https://<site>/ODVGateway/?sessiondata=<token>"` must show exactly one
  `Referrer-Policy` line with that value
- verify that the Kestrel `Server` response header is disabled or removed by
  the host reverse proxy; the gateway disables it by default for standalone
  Kestrel deployments
- treat prepared sessions as process-local memory: restarts clear pending
  handoffs, and multi-instance deployments need sticky routing or a shared
  session-store implementation before requests can move between instances
- note that gateway error responses do not echo raw exception messages or
  stack traces; keep full diagnostic details in server-side logs

## Public Repository Scope

This repository should not contain customer-specific configuration, deployment
secrets, credentials, production URLs, private file-share paths, or environment
specific metadata mappings. Keep those values in private deployment
configuration or private operations repositories.

The `WebClient` wording in this repository describes a generic handoff contract
for host web clients. It is not intended to identify a specific customer,
vendor, or protected production system.

## Operational Guidance

- Review `appsettings.json` before deploying to any shared or production
  environment.
- Treat ignored `artifacts/`, `publish/`, and runtime folders as local build or
  deployment output, not source-controlled configuration.
- Do not expose direct source-file access without explicit trusted roots.
- Do not expose the gateway directly to untrusted networks unless the host
  system, reverse proxy, and gateway allowlists are configured together.
- Rotate any deployment secrets immediately if they are accidentally committed
  or included in published artifacts.

## EU Cyber Resilience Act

The maintainer is Optimal2 AB, Sweden. These practices support the obligations of
Regulation (EU) 2024/2847 (Cyber Resilience Act) where they apply:

- **Coordinated vulnerability disclosure.** Report vulnerabilities privately by e-mail (see above) or through
  GitHub private vulnerability reporting (the repository's Security tab, "Report a
  vulnerability"). It is enabled for this repository. Fixed vulnerabilities are
  published as GitHub security advisories.
- **Software bill of materials.** From the first release after this policy update, each GitHub release carries `ODVGateway-sbom-vX.Y.Z.cdx.json`, a CycloneDX SBOM of the published project and its project references (test and development dependencies excluded).
- **Actively exploited vulnerabilities and severe incidents** affecting a supported
  release are handled under the CRA reporting obligations, which apply from
  11 September 2026.
