using System.Net;
using ODVGateway.Models;
using ODVGateway.Options;

namespace ODVGateway.Services;

public enum WebClientFallbackUrlKind
{
    None,
    FilePath,
    Template
}

public sealed record WebClientFallbackUrlResult(string? Url, WebClientFallbackUrlKind Kind)
{
    public static readonly WebClientFallbackUrlResult None = new(null, WebClientFallbackUrlKind.None);
}

public sealed class WebClientFallbackUrlBuilder
{
    public WebClientFallbackUrlResult BuildFallbackUrl(
        HttpRequest request,
        string sessionKey,
        GatewaySourceFile file,
        WebClientSourceFallbackOptions options)
    {
        if (!options.Enabled || !options.UseWhenDirectFileMissing)
        {
            return WebClientFallbackUrlResult.None;
        }

        if (options.UseFilePathUrlWhenDirectFileMissing)
        {
            var filePathUrl = BuildBrowserUrlFromSourcePath(request, file.FilePath, options);
            if (filePathUrl is not null)
            {
                return new WebClientFallbackUrlResult(filePathUrl, WebClientFallbackUrlKind.FilePath);
            }
        }

        if (string.IsNullOrWhiteSpace(options.UrlTemplate) || string.IsNullOrWhiteSpace(file.FileId))
        {
            return WebClientFallbackUrlResult.None;
        }

        var url = options.UrlTemplate
            .Replace("{fileId}", Uri.EscapeDataString(file.FileId), StringComparison.OrdinalIgnoreCase)
            .Replace("{sessionKey}", Uri.EscapeDataString(sessionKey), StringComparison.OrdinalIgnoreCase)
            .Replace("{fileIndex}", file.Index.ToString(System.Globalization.CultureInfo.InvariantCulture), StringComparison.OrdinalIgnoreCase)
            .Replace("{extension}", Uri.EscapeDataString(file.Extension ?? string.Empty), StringComparison.OrdinalIgnoreCase);

        if (Uri.TryCreate(url, UriKind.Absolute, out var absolute) &&
            (absolute.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) ||
             absolute.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
        {
            return IsAllowedFallbackUrl(request, absolute, options)
                ? new WebClientFallbackUrlResult(absolute.ToString(), WebClientFallbackUrlKind.Template)
                : WebClientFallbackUrlResult.None;
        }

        if (url.StartsWith("/", StringComparison.Ordinal))
        {
            var composed = $"{request.Scheme}://{request.Host}{url}";
            return Uri.TryCreate(composed, UriKind.Absolute, out var composedUri) &&
                IsAllowedFallbackUrl(request, composedUri, options)
                ? new WebClientFallbackUrlResult(composed, WebClientFallbackUrlKind.Template)
                : WebClientFallbackUrlResult.None;
        }

        var basePath = request.PathBase.HasValue ? request.PathBase.Value : string.Empty;
        var based = $"{request.Scheme}://{request.Host}{basePath}/{url.TrimStart('/')}";
        return Uri.TryCreate(based, UriKind.Absolute, out var basedUri) &&
            IsAllowedFallbackUrl(request, basedUri, options)
            ? new WebClientFallbackUrlResult(based, WebClientFallbackUrlKind.Template)
            : WebClientFallbackUrlResult.None;
    }

    private static string? BuildBrowserUrlFromSourcePath(
        HttpRequest request,
        string? sourcePath,
        WebClientSourceFallbackOptions options)
    {
        var raw = sourcePath?.Trim();
        if (string.IsNullOrWhiteSpace(raw)) return null;

        // A scheme-relative ("//host/path") reference carries the request
        // scheme. Check it before Uri.TryCreate: on .NET "//host/path"
        // parses as an absolute file:// URI, which would take the absolute
        // branch below and be rejected as a non-http(s) URL.
        if (raw.StartsWith("//", StringComparison.Ordinal))
        {
            var schemeRelative = $"{request.Scheme}:{raw}";
            return Uri.TryCreate(schemeRelative, UriKind.Absolute, out var schemeRelativeUri) &&
                IsAllowedFallbackUrl(request, schemeRelativeUri, options)
                ? schemeRelativeUri.ToString()
                : null;
        }

        if (Uri.TryCreate(raw, UriKind.Absolute, out var absolute))
        {
            if (absolute.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) ||
                absolute.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                return IsAllowedFallbackUrl(request, absolute, options)
                    ? absolute.ToString()
                    : null;
            }

            return null;
        }

        if (raw.StartsWith("/", StringComparison.Ordinal))
        {
            var composed = $"{request.Scheme}://{request.Host}{raw}";
            return Uri.TryCreate(composed, UriKind.Absolute, out var composedUri) &&
                IsAllowedFallbackUrl(request, composedUri, options)
                ? composed
                : null;
        }

        if (LooksLikeLocalFilePath(raw)) return null;

        var based = $"{request.Scheme}://{request.Host}/{raw.TrimStart('/')}";
        return Uri.TryCreate(based, UriKind.Absolute, out var basedUri) &&
            IsAllowedFallbackUrl(request, basedUri, options)
            ? based
            : null;
    }

    /// <summary>
    /// The single host rule for WebClient fallback URLs. The gateway proxy calls
    /// it for the initial URL and for every redirect hop, and the builder calls
    /// it when it builds a URL, so both paths enforce the same allowedHosts and
    /// requireSameHost rules.
    /// "Same host" additionally requires the request host itself to be grounded
    /// in server-side identity: either the configured host-filtering
    /// "AllowedHosts" list names it (host filtering already constrains real
    /// request Hosts to that list), or the connection's local endpoint carries
    /// it. A request Host that matches neither is not trusted for server-side
    /// fetches, even when the target names that same request Host.
    /// </summary>
    public static bool IsAllowedFallbackUrl(
        HttpRequest request,
        Uri absolute,
        WebClientSourceFallbackOptions options)
    {
        if (!absolute.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) &&
            !absolute.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        var allowedHosts = options.AllowedHosts
            .Where(host => !string.IsNullOrWhiteSpace(host))
            .ToArray();
        if (allowedHosts.Any(host => HostMatches(host, absolute)))
        {
            return true;
        }

        return !options.RequireSameHost || IsSameHostTarget(request, absolute, options);
    }

    /// <summary>
    /// Parses the ASP.NET Core host-filtering "AllowedHosts" configuration
    /// value: a semicolon-separated list. Blank entries are dropped; "*"
    /// entries are kept so callers can tell "accepts any host" apart from a
    /// concrete list.
    /// </summary>
    public static IReadOnlyList<string> ParseHostFilteringAllowedHosts(string? configuredValue)
    {
        if (string.IsNullOrWhiteSpace(configuredValue))
        {
            return [];
        }

        return configuredValue
            .Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Where(entry => !string.IsNullOrWhiteSpace(entry))
            .ToArray();
    }

    /// <summary>
    /// Whether host filtering accepts any host: no concrete entry besides "*".
    /// </summary>
    public static bool IsHostFilteringUnrestricted(IEnumerable<string>? snapshot)
    {
        if (snapshot is null)
        {
            return true;
        }

        return !snapshot.Any(entry =>
            !string.IsNullOrWhiteSpace(entry) &&
            !entry.Trim().Equals("*", StringComparison.Ordinal));
    }

    private static bool IsSameHostTarget(
        HttpRequest request,
        Uri absolute,
        WebClientSourceFallbackOptions options)
    {
        if (!absolute.Scheme.Equals(request.Scheme, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        if (!absolute.Host.Equals(request.Host.Host, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        // Uri.Port is always the effective port. A Host header without a port
        // means the scheme default, so an absolute URL to the same host on
        // another port is refused here instead of passing with a null
        // configured port.
        if (absolute.Port != GetEffectivePort(request.Host.Port, request.Scheme))
        {
            return false;
        }

        return IsRequestHostGrounded(request, options.HostFilteringAllowedHosts);
    }

    private static int GetEffectivePort(int? port, string scheme)
    {
        if (port.HasValue)
        {
            return port.Value;
        }

        if (scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase))
        {
            return 80;
        }

        if (scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return 443;
        }

        return -1;
    }

    private static bool IsRequestHostGrounded(HttpRequest request, string[] hostFilteringAllowedHosts)
    {
        var requestHost = request.Host.Host;
        if (!IsHostFilteringUnrestricted(hostFilteringAllowedHosts))
        {
            // The operator declared the gateway's host names. Compare by name
            // only: the arrival port is echoed into same-host targets and is
            // checked there.
            return hostFilteringAllowedHosts.Any(entry => HostFilteringEntryMatchesHost(entry, requestHost));
        }

        var local = request.HttpContext.Connection.LocalIpAddress;
        if (local is null)
        {
            return false;
        }

        // "localhost" always resolves to the loopback family. It is grounded
        // only when the connection itself arrived on loopback, so a remote
        // caller cannot use it to reach loopback services.
        if (requestHost.Equals("localhost", StringComparison.OrdinalIgnoreCase))
        {
            return IPAddress.IsLoopback(local);
        }

        if (!IPAddress.TryParse(requestHost, out var requestIp))
        {
            return false;
        }

        if (IPAddress.IsLoopback(requestIp))
        {
            return IPAddress.IsLoopback(local);
        }

        return NormalizeAddress(requestIp).Equals(NormalizeAddress(local));
    }

    private static IPAddress NormalizeAddress(IPAddress address)
    {
        return address.IsIPv4MappedToIPv6 ? address.MapToIPv4() : address;
    }

    private static bool HostFilteringEntryMatchesHost(string entry, string requestHost)
    {
        var normalized = entry.Trim();
        if (normalized.Length == 0 || normalized.Equals("*", StringComparison.Ordinal))
        {
            return false;
        }

        // Only treat the entry as a URI when it carries an explicit http/https
        // scheme, mirroring HostMatches.
        if (Uri.TryCreate(normalized, UriKind.Absolute, out var normalizedUri) &&
            (normalizedUri.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) ||
             normalizedUri.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
        {
            return normalizedUri.Host.Equals(requestHost, StringComparison.OrdinalIgnoreCase);
        }

        // Bare "host" and "host:port" entries (including bracketed IPv6) share
        // one parse through a synthetic http URI.
        if (Uri.TryCreate("http://" + normalized, UriKind.Absolute, out var prefixedUri))
        {
            return prefixedUri.Host.Equals(requestHost, StringComparison.OrdinalIgnoreCase);
        }

        return normalized.Equals(requestHost, StringComparison.OrdinalIgnoreCase);
    }

    private static bool HostMatches(string configuredHost, Uri absolute)
    {
        var normalizedHost = configuredHost.Trim();
        if (string.IsNullOrWhiteSpace(normalizedHost))
        {
            return false;
        }

        // Only treat the entry as a URI when it carries an explicit http/https
        // scheme. On .NET, a bare "host:port" entry parses as an absolute URI
        // whose scheme is the host text and whose Host is empty, which would
        // otherwise make the port-split branch below unreachable.
        if (Uri.TryCreate(normalizedHost, UriKind.Absolute, out var configuredUri) &&
            (configuredUri.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) ||
             configuredUri.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
        {
            return HostAndPortMatch(
                configuredUri.Host,
                configuredUri.IsDefaultPort ? null : configuredUri.Port,
                absolute);
        }

        var configuredPort = (int?)null;
        var portSeparatorIndex = normalizedHost.LastIndexOf(':');
        if (portSeparatorIndex > 0 &&
            int.TryParse(normalizedHost[(portSeparatorIndex + 1)..], out var parsedPort))
        {
            configuredPort = parsedPort;
            normalizedHost = normalizedHost[..portSeparatorIndex];
        }

        return HostAndPortMatch(normalizedHost, configuredPort, absolute);
    }

    private static bool HostAndPortMatch(string configuredHost, int? configuredPort, Uri absolute)
    {
        if (!configuredHost.Equals(absolute.Host, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        return configuredPort is null || configuredPort.Value == absolute.Port;
    }

    private static bool LooksLikeLocalFilePath(string value)
    {
        if (string.IsNullOrWhiteSpace(value)) return false;
        if (value.StartsWith(@"\\", StringComparison.Ordinal)) return true;
        if (value.Length >= 3 &&
            char.IsLetter(value[0]) &&
            value[1] == ':' &&
            (value[2] == '\\' || value[2] == '/'))
        {
            return true;
        }

        return value.Contains('\\', StringComparison.Ordinal);
    }
}
