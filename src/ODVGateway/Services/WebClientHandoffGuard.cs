using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Primitives;
using Microsoft.Extensions.Options;
using ODVGateway.Options;

namespace ODVGateway.Services;

public sealed class WebClientHandoffGuard
{
    // Synthetic http(s) origin used when classifying configured entries
    // outside an HTTP request. Relative ("/app") and host-only
    // ("webclient.example") entries only need an http(s) scheme and a host
    // to parse, which is exactly how they resolve for a real request.
    private const string ClassificationScheme = "https";
    private const string ClassificationHost = "gateway.invalid";

    private readonly IOptionsMonitor<ODVGatewayOptions> _options;
    private readonly ILogger<WebClientHandoffGuard> _logger;
    private readonly object _invalidLogLock = new();
    private long _rejectedCount;
    private string? _lastLoggedInvalidConfiguration;

    public WebClientHandoffGuard(
        IOptionsMonitor<ODVGatewayOptions> options,
        ILogger<WebClientHandoffGuard> logger)
    {
        _options = options;
        _logger = logger;
    }

    public long RejectedCount => Interlocked.Read(ref _rejectedCount);

    /// <summary>
    /// Classifies the currently configured <c>webClientHandoff.allowedInitiatorUrls</c>
    /// entries into valid and invalid entries. Reads the current options value on
    /// every call (no caching, no logging side effect), so it can be used by the
    /// startup warning and by <c>/health</c> to report the effective allowlist.
    /// </summary>
    /// <remarks>
    /// Blank entries are ignored and never count as configured or invalid. A
    /// relative entry (<c>/path</c>) or a host-only entry (<c>host[:port]</c>)
    /// is classified as valid when it parses against an http(s) origin with a
    /// plausible host, matching how <see cref="Validate"/> resolves it for a
    /// real request. An entry that contains a scheme separator (<c>://</c>)
    /// must parse as an absolute http(s) URI with a plausible host; otherwise
    /// it is invalid and the host-only fallback is never applied to it. The
    /// same holds for an entry that names a URI scheme (RFC 3986: a letter
    /// followed by letters, digits, <c>+</c>, <c>-</c> or <c>.</c>) with a
    /// single slash or none (for example <c>https:/x.se</c> or
    /// <c>ftp:/x.se</c>), and for <c>http</c>/<c>https</c> followed by a port
    /// digit (for example <c>http:80</c> or <c>https:443</c>). Any other name
    /// followed by a digit (a <c>host:port</c> entry such as
    /// <c>host:8080</c>) keeps the host-only fallback.
    /// </remarks>
    public InitiatorConfigurationStatus GetInitiatorConfigurationStatus()
    {
        var handoffOptions = _options.CurrentValue.WebClientHandoff;
        var classification = ClassifyAllowedInitiators(
            handoffOptions.AllowedInitiatorUrls,
            ClassificationScheme,
            ClassificationHost);
        return new InitiatorConfigurationStatus(
            classification.ValidEntries.Count,
            classification.InvalidEntries,
            FailsClosed: classification.ConfiguredEntryCount > 0 && classification.ValidEntries.Count == 0);
    }

    public HandoffGuardResult Validate(HttpRequest request)
    {
        var options = _options.CurrentValue.WebClientHandoff;
        var classification = ClassifyAllowedInitiators(
            options.AllowedInitiatorUrls,
            request.Scheme,
            request.Host.Value ?? string.Empty);
        LogInvalidEntriesOnce(options.AllowedInitiatorUrls, classification);

        if (classification.ConfiguredEntryCount == 0)
        {
            // Intentionally empty list: the legacy fail-open development mode.
            return HandoffGuardResult.Allowed();
        }

        if (classification.ValidEntries.Count == 0)
        {
            // Entries are configured but none parses. Allowing the request would
            // turn a typo in the configuration into "everything allowed", so the
            // guard fails closed instead of treating the list as empty.
            return Reject(
                "webClientHandoff.allowedInitiatorUrls is configured but no entry could be parsed, " +
                "so the handoff guard rejects the request.",
                TryGetSafeInitiator(request.Headers.Referer) ?? TryGetSafeInitiator(request.Headers.Origin));
        }

        var allowedInitiators = classification.ValidEntries
            .Distinct()
            .ToArray();

        if (TryMatchHeader(request.Headers.Referer, allowedInitiators, includePath: true, out var referer))
        {
            return HandoffGuardResult.Allowed(referer);
        }

        if (TryMatchHeader(request.Headers.Origin, allowedInitiators, includePath: false, out var origin))
        {
            return HandoffGuardResult.Allowed(origin);
        }

        var hasInitiatorHeader =
            !StringValues.IsNullOrEmpty(request.Headers.Referer) ||
            !StringValues.IsNullOrEmpty(request.Headers.Origin);
        if (!hasInitiatorHeader && options.AllowMissingInitiatorHeaders)
        {
            return HandoffGuardResult.Allowed();
        }

        // TryMatchHeader leaves the last parseable initiator in the out
        // variable even when nothing matched, so the rejection log can name
        // the initiator that was refused instead of logging an empty one.
        // The text is scheme://authority + path only (no query), built from
        // an http(s) URI, so it is safe to log.
        return Reject(
            hasInitiatorHeader
                ? "The request initiator is not allowed for ODVGateway handoff."
                : "The request did not include Origin or Referer headers for ODVGateway handoff.",
            referer ?? origin);
    }

    private HandoffGuardResult Reject(string reason, string? initiator)
    {
        Interlocked.Increment(ref _rejectedCount);
        return HandoffGuardResult.Rejected(reason, initiator);
    }

    private void LogInvalidEntriesOnce(
        IEnumerable<string>? configuredUrls,
        InitiatorClassification classification)
    {
        if (classification.InvalidEntries.Count == 0)
        {
            // Clear the marker so a later return to an earlier invalid
            // configuration is logged again.
            Volatile.Write(ref _lastLoggedInvalidConfiguration, null);
            return;
        }

        // Options can change at runtime through IOptionsMonitor. Log once per
        // distinct configured list, not once per request.
        var configurationKey = string.Join('\n', (configuredUrls ?? [])
            .Select(url => url?.Trim())
            .Where(url => !string.IsNullOrWhiteSpace(url)));
        if (string.Equals(Volatile.Read(ref _lastLoggedInvalidConfiguration), configurationKey, StringComparison.Ordinal))
        {
            return;
        }

        lock (_invalidLogLock)
        {
            if (string.Equals(_lastLoggedInvalidConfiguration, configurationKey, StringComparison.Ordinal))
            {
                return;
            }

            var invalidText = string.Join(", ", classification.InvalidEntries);
            if (classification.ValidEntries.Count == 0)
            {
                _logger.LogWarning(
                    "webClientHandoff.allowedInitiatorUrls contains only entries that cannot be parsed ({InvalidEntries}). " +
                    "No valid initiator is configured, so WebClientHandoffGuard fails closed and rejects every handoff request.",
                    invalidText);
            }
            else
            {
                _logger.LogWarning(
                    "webClientHandoff.allowedInitiatorUrls contains entries that cannot be parsed and were ignored ({InvalidEntries}). " +
                    "{ValidCount} valid entries remain.",
                    invalidText,
                    classification.ValidEntries.Count);
            }

            Volatile.Write(ref _lastLoggedInvalidConfiguration, configurationKey);
        }
    }

    private static InitiatorClassification ClassifyAllowedInitiators(
        IEnumerable<string>? configuredUrls,
        string scheme,
        string host)
    {
        var valid = new List<AllowedInitiator>();
        var invalid = new List<string>();
        var configuredCount = 0;

        foreach (var configuredUrl in configuredUrls ?? [])
        {
            var trimmed = configuredUrl?.Trim();
            if (string.IsNullOrWhiteSpace(trimmed))
            {
                continue;
            }

            configuredCount++;
            var initiator = NormalizeAllowedInitiator(scheme, host, trimmed);
            if (initiator is null)
            {
                invalid.Add(trimmed);
            }
            else
            {
                valid.Add(initiator);
            }
        }

        return new InitiatorClassification(
            configuredCount,
            valid,
            invalid.Distinct(StringComparer.Ordinal).ToArray());
    }

    private static AllowedInitiator? NormalizeAllowedInitiator(string scheme, string host, string trimmed)
    {
        // An entry that carries a scheme separator is an absolute URL and is
        // only valid when it parses as an http(s) URI with a plausible host.
        // Without this rule, entries such as "https://*.example.se" fall
        // through to the host-only branch, where "{scheme}://https://*.example.se"
        // can parse with the host "https" and silently count as valid.
        if (trimmed.Contains("://", StringComparison.Ordinal))
        {
            return Uri.TryCreate(trimmed, UriKind.Absolute, out var absolute) &&
                IsHttpUri(absolute) &&
                IsPlausibleHost(absolute.Host)
                ? AllowedInitiator.FromUri(absolute)
                : null;
        }

        if (trimmed.StartsWith("/", StringComparison.Ordinal))
        {
            return Uri.TryCreate($"{scheme}://{host}{trimmed}", UriKind.Absolute, out var relativeToGateway) &&
                IsHttpUri(relativeToGateway) &&
                IsPlausibleHost(relativeToGateway.Host)
                ? AllowedInitiator.FromUri(relativeToGateway)
                : null;
        }

        // A scheme-prefixed entry with a single slash or none (for example
        // "https:/x.se" or "ftp:/x.se") names a URI scheme but is not an
        // absolute URL. It must not fall through to the host-only branch,
        // where "https://https:/x.se" parses with host "https" and silently
        // counts as valid. The same holds for "http"/"https" followed by a
        // port digit ("http:80", "https:443"): that spelling is
        // indistinguishable from a mistyped absolute URL, and the host-only
        // fallback would parse it with host "https". Any other name followed
        // by a digit ("host:8080") is a host:port entry and keeps the
        // host-only fallback.
        if (IsSchemePrefixedEntry(trimmed))
        {
            return null;
        }

        return Uri.TryCreate($"{scheme}://{trimmed}", UriKind.Absolute, out var hostOnly) &&
            IsHttpUri(hostOnly) &&
            IsPlausibleHost(hostOnly.Host)
            ? AllowedInitiator.FromUri(hostOnly)
            : null;
    }

    private static bool IsSchemePrefixedEntry(string trimmed)
    {
        var colon = trimmed.IndexOf(':');
        if (colon <= 0 || !IsUriSchemeSyntax(trimmed.AsSpan(0, colon)))
        {
            return false;
        }

        // "http"/"https" before the first ":" is always a mistyped absolute
        // URL, even when a port digit follows ("http:80", "https:443"): as a
        // host-only entry "https://https:443" parses with host "https" and
        // silently counts as valid, while no real sender can match it.
        if ((colon == 4 && trimmed.StartsWith("http:", StringComparison.OrdinalIgnoreCase)) ||
            (colon == 5 && trimmed.StartsWith("https:", StringComparison.OrdinalIgnoreCase)))
        {
            return true;
        }

        // Any other name followed by a digit ("host:8080") is a "host:port"
        // entry and keeps the host-only fallback.
        return colon + 1 >= trimmed.Length || !char.IsAsciiDigit(trimmed[colon + 1]);
    }

    private static bool IsUriSchemeSyntax(ReadOnlySpan<char> token)
    {
        // RFC 3986 section 3.1: scheme = ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ).
        if (!char.IsAsciiLetter(token[0]))
        {
            return false;
        }

        foreach (var character in token[1..])
        {
            if (!char.IsAsciiLetterOrDigit(character) && character != '+' && character != '-' && character != '.')
            {
                return false;
            }
        }

        return true;
    }

    private static bool IsPlausibleHost(string host)
    {
        if (string.IsNullOrWhiteSpace(host) ||
            host.Contains('*') ||
            host.IndexOfAny(['/', '\\', '@', '?', '#']) >= 0)
        {
            return false;
        }

        foreach (var character in host)
        {
            if (char.IsWhiteSpace(character) || char.IsControl(character))
            {
                return false;
            }
        }

        var checkableHost = host.StartsWith('[') && host.EndsWith(']')
            ? host[1..^1]
            : host;
        return Uri.CheckHostName(checkableHost) != UriHostNameType.Unknown;
    }

    private static bool TryMatchHeader(
        StringValues headerValues,
        IReadOnlyList<AllowedInitiator> allowedInitiators,
        bool includePath,
        out string? safeInitiator)
    {
        safeInitiator = null;
        foreach (var rawValue in headerValues)
        {
            if (!Uri.TryCreate(rawValue, UriKind.Absolute, out var initiator))
            {
                continue;
            }

            safeInitiator = ToSafeInitiatorText(initiator);
            if (allowedInitiators.Any(allowed => IsAllowedInitiator(initiator, allowed, includePath)))
            {
                return true;
            }
        }

        return false;
    }

    private static string? TryGetSafeInitiator(StringValues headerValues)
    {
        foreach (var rawValue in headerValues)
        {
            if (Uri.TryCreate(rawValue, UriKind.Absolute, out var initiator))
            {
                return ToSafeInitiatorText(initiator);
            }
        }

        return null;
    }

    private static bool IsAllowedInitiator(Uri initiator, AllowedInitiator allowed, bool includePath)
    {
        if (!IsHttpUri(initiator))
        {
            return false;
        }

        if (!allowed.Scheme.Equals(initiator.Scheme, StringComparison.OrdinalIgnoreCase) ||
            !allowed.Host.Equals(initiator.Host, StringComparison.OrdinalIgnoreCase) ||
            allowed.Port != initiator.Port)
        {
            return false;
        }

        if (!allowed.RequiresPathMatch)
        {
            return true;
        }

        return includePath && PathMatches(initiator.AbsolutePath, allowed.PathPrefix);
    }

    private static bool PathMatches(string candidatePath, string allowedPath)
    {
        if (allowedPath.EndsWith("/", StringComparison.Ordinal))
        {
            return candidatePath.StartsWith(allowedPath, StringComparison.OrdinalIgnoreCase);
        }

        return candidatePath.Equals(allowedPath, StringComparison.OrdinalIgnoreCase) ||
            candidatePath.StartsWith(allowedPath + "/", StringComparison.OrdinalIgnoreCase);
    }

    private static bool IsHttpUri(Uri uri)
    {
        return uri.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) ||
            uri.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
    }

    private static string ToSafeInitiatorText(Uri initiator)
    {
        return $"{initiator.Scheme}://{initiator.Authority}{initiator.AbsolutePath}";
    }

    private sealed record InitiatorClassification(
        int ConfiguredEntryCount,
        IReadOnlyList<AllowedInitiator> ValidEntries,
        IReadOnlyList<string> InvalidEntries);
}

/// <summary>
/// Classification of the configured <c>webClientHandoff.allowedInitiatorUrls</c>
/// entries as returned by <see cref="WebClientHandoffGuard.GetInitiatorConfigurationStatus"/>.
/// </summary>
/// <param name="ValidCount">
/// Number of non-blank configured entries that parse to an http(s) initiator
/// with a plausible host. Blank entries are ignored, and duplicate entries are
/// counted per configured entry. Relative (<c>/path</c>) and host-only
/// (<c>host[:port]</c>) entries are resolved against an https origin, the same
/// way <see cref="WebClientHandoffGuard.Validate"/> resolves them for a real
/// http(s) request. An entry containing <c>://</c> must parse as an absolute
/// http(s) URI and never falls back to host-only resolution, as must an entry
/// that names a URI scheme with a single slash or none (for example
/// <c>https:/x.se</c> or <c>ftp:/x.se</c>) and an entry naming
/// <c>http</c>/<c>https</c> with a port digit (for example <c>http:80</c> or
/// <c>https:443</c>); any other <c>host:port</c> entry such as
/// <c>host:8080</c> is not scheme-prefixed and keeps the host-only fallback.
/// </param>
/// <param name="InvalidEntries">
/// Trimmed configured entry texts that cannot be parsed, in configuration order
/// and without duplicates. Blank entries are not included. Empty when every
/// non-blank entry is valid or none is configured.
/// </param>
/// <param name="FailsClosed">
/// <see langword="true"/> when at least one non-blank entry is configured and
/// none parses; <see cref="WebClientHandoffGuard.Validate"/> then rejects every
/// handoff request and increments <see cref="WebClientHandoffGuard.RejectedCount"/>.
/// <see langword="false"/> for an intentionally empty list (no entries or only
/// blank entries, which keeps the legacy fail-open behaviour) and for any
/// configuration with at least one valid entry.
/// </param>
public sealed record InitiatorConfigurationStatus(
    int ValidCount,
    IReadOnlyList<string> InvalidEntries,
    bool FailsClosed);

public sealed record HandoffGuardResult(bool IsAllowed, string? Reason, string? Initiator)
{
    public static HandoffGuardResult Allowed(string? initiator = null)
    {
        return new HandoffGuardResult(true, null, initiator);
    }

    public static HandoffGuardResult Rejected(string reason, string? initiator = null)
    {
        return new HandoffGuardResult(false, reason, initiator);
    }
}

internal sealed record AllowedInitiator(
    string Scheme,
    string Host,
    int Port,
    string PathPrefix,
    bool RequiresPathMatch)
{
    public static AllowedInitiator FromUri(Uri uri)
    {
        var path = uri.AbsolutePath;
        var requiresPathMatch = !string.IsNullOrWhiteSpace(path) && path != "/";
        return new AllowedInitiator(
            uri.Scheme,
            uri.Host,
            uri.Port,
            requiresPathMatch ? path : "/",
            requiresPathMatch);
    }
}
