using System.Collections.Concurrent;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using ODVGateway.Models;
using ODVGateway.Options;

namespace ODVGateway.Services;

/// <summary>
/// Resolves host names and enumerates this machine's addresses for the
/// same-host grounding rule. Injectable so Tier D tests need no network.
/// </summary>
public interface IWebClientHostAddressResolver
{
    IPAddress[] ResolveHost(string host);
    IPAddress[] GetLocalAddresses();
}

public sealed class SystemWebClientHostAddressResolver : IWebClientHostAddressResolver
{
    private static readonly TimeSpan CacheLifetime = TimeSpan.FromSeconds(60);

    // The cache is keyed by caller-supplied host names, so it must stay
    // bounded: expired entries are swept and then the earliest-expiring
    // entries are evicted once the cap is reached.
    internal const int MaxCacheEntries = 2048;

    private readonly ConcurrentDictionary<string, (DateTimeOffset ExpiresUtc, IPAddress[] Addresses)> _cache =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly object _cacheGate = new();
    private readonly Func<string, IPAddress[]> _resolveAddresses;

    public SystemWebClientHostAddressResolver() : this(null)
    {
    }

    internal SystemWebClientHostAddressResolver(Func<string, IPAddress[]>? resolveAddresses)
    {
        _resolveAddresses = resolveAddresses ?? (host => Dns.GetHostAddresses(host));
    }

    internal int CacheEntryCount => _cache.Count;

    public IPAddress[] ResolveHost(string host)
    {
        // Syntactically invalid names are neither resolved nor cached, so
        // random invalid names cannot trigger a lookup or grow the cache.
        if (!IsValidHostName(host))
        {
            return [];
        }

        if (IPAddress.TryParse(host, out var ipAddress))
        {
            return [ipAddress];
        }

        return GetCached("host:" + host, () =>
        {
            try
            {
                return _resolveAddresses(host);
            }
            catch (Exception ex) when (ex is SocketException or ArgumentException)
            {
                return [];
            }
        });
    }

    internal static bool IsValidHostName(string? host)
    {
        if (string.IsNullOrWhiteSpace(host) || host.Length > 253)
        {
            return false;
        }

        return Uri.CheckHostName(host) == UriHostNameType.Dns;
    }

    public IPAddress[] GetLocalAddresses()
    {
        return GetCached("local", () =>
        {
            var addresses = new List<IPAddress>();
            try
            {
                foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (adapter.OperationalStatus != OperationalStatus.Up)
                    {
                        continue;
                    }

                    foreach (var unicast in adapter.GetIPProperties().UnicastAddresses)
                    {
                        addresses.Add(unicast.Address);
                    }
                }
            }
            catch (NetworkInformationException)
            {
                return [];
            }

            return addresses.ToArray();
        });
    }

    private IPAddress[] GetCached(string key, Func<IPAddress[]> load)
    {
        if (_cache.TryGetValue(key, out var entry) && entry.ExpiresUtc > DateTimeOffset.UtcNow)
        {
            return entry.Addresses;
        }

        var addresses = load();
        lock (_cacheGate)
        {
            if (!_cache.ContainsKey(key) && _cache.Count >= MaxCacheEntries)
            {
                var now = DateTimeOffset.UtcNow;
                foreach (var pair in _cache.Where(pair => pair.Value.ExpiresUtc <= now).ToArray())
                {
                    _cache.TryRemove(pair.Key, out _);
                }

                while (_cache.Count >= MaxCacheEntries)
                {
                    var oldest = _cache.MinBy(pair => pair.Value.ExpiresUtc);
                    if (oldest.Key is null || !_cache.TryRemove(oldest.Key, out _))
                    {
                        break;
                    }
                }
            }

            _cache[key] = (DateTimeOffset.UtcNow.Add(CacheLifetime), addresses);
        }

        return addresses;
    }
}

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
    internal static readonly SystemWebClientHostAddressResolver DefaultResolver = new();

    // Set by startup middleware before forwarded-header processing replaces
    // Connection.RemoteIpAddress with the forwarded client address, so the
    // arrival-port rule can tell a proxy-supplied Host from a direct one.
    internal const string OriginalRemoteIpAddressItemKey = "ODVGateway.OriginalRemoteIpAddress";

    private readonly IWebClientHostAddressResolver _resolver;

    public WebClientFallbackUrlBuilder() : this(DefaultResolver)
    {
    }

    public WebClientFallbackUrlBuilder(IWebClientHostAddressResolver resolver)
    {
        _resolver = resolver;
    }

    /// <summary>
    /// Builds a URL the gateway itself may fetch server-side. The request
    /// host must be grounded (see <see cref="IsAllowedFallbackUrl"/>).
    /// </summary>
    public WebClientFallbackUrlResult BuildFallbackUrl(
        HttpRequest request,
        string sessionKey,
        GatewaySourceFile file,
        WebClientSourceFallbackOptions options)
    {
        return BuildInternal(request, sessionKey, file, options, forServerSideFetch: true);
    }

    /// <summary>
    /// Builds a URL handed only to the caller's browser (bundle entries the
    /// gateway does not proxy). This keeps the pre-grounding behaviour:
    /// relative references are composed from the request host and absolute
    /// references use the historical same-host check without grounding or
    /// arrival-port checks, because the browser - not the gateway - fetches
    /// them. Server-side fetches never use this entry point; they re-check
    /// with the grounded rule in the fetch path before any request is sent.
    /// </summary>
    public WebClientFallbackUrlResult BuildBrowserFallbackUrl(
        HttpRequest request,
        string sessionKey,
        GatewaySourceFile file,
        WebClientSourceFallbackOptions options)
    {
        return BuildInternal(request, sessionKey, file, options, forServerSideFetch: false);
    }

    private WebClientFallbackUrlResult BuildInternal(
        HttpRequest request,
        string sessionKey,
        GatewaySourceFile file,
        WebClientSourceFallbackOptions options,
        bool forServerSideFetch)
    {
        if (!options.Enabled || !options.UseWhenDirectFileMissing)
        {
            return WebClientFallbackUrlResult.None;
        }

        if (options.UseFilePathUrlWhenDirectFileMissing)
        {
            var filePathUrl = BuildBrowserUrlFromSourcePath(request, file.FilePath, options, forServerSideFetch);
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
            return IsAllowedForContext(request, absolute, options, forServerSideFetch)
                ? new WebClientFallbackUrlResult(absolute.ToString(), WebClientFallbackUrlKind.Template)
                : WebClientFallbackUrlResult.None;
        }

        if (url.StartsWith("/", StringComparison.Ordinal))
        {
            var composed = $"{request.Scheme}://{request.Host}{url}";
            if (!forServerSideFetch)
            {
                return new WebClientFallbackUrlResult(composed, WebClientFallbackUrlKind.Template);
            }

            return Uri.TryCreate(composed, UriKind.Absolute, out var composedUri) &&
                IsAllowedForContext(request, composedUri, options, forServerSideFetch)
                ? new WebClientFallbackUrlResult(composed, WebClientFallbackUrlKind.Template)
                : WebClientFallbackUrlResult.None;
        }

        var basePath = request.PathBase.HasValue ? request.PathBase.Value : string.Empty;
        var based = $"{request.Scheme}://{request.Host}{basePath}/{url.TrimStart('/')}";
        if (!forServerSideFetch)
        {
            return new WebClientFallbackUrlResult(based, WebClientFallbackUrlKind.Template);
        }

        return Uri.TryCreate(based, UriKind.Absolute, out var basedUri) &&
            IsAllowedForContext(request, basedUri, options, forServerSideFetch)
            ? new WebClientFallbackUrlResult(based, WebClientFallbackUrlKind.Template)
            : WebClientFallbackUrlResult.None;
    }

    private string? BuildBrowserUrlFromSourcePath(
        HttpRequest request,
        string? sourcePath,
        WebClientSourceFallbackOptions options,
        bool forServerSideFetch)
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
                IsAllowedForContext(request, schemeRelativeUri, options, forServerSideFetch)
                ? schemeRelativeUri.ToString()
                : null;
        }

        if (Uri.TryCreate(raw, UriKind.Absolute, out var absolute))
        {
            if (absolute.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) ||
                absolute.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                return IsAllowedForContext(request, absolute, options, forServerSideFetch)
                    ? absolute.ToString()
                    : null;
            }

            return null;
        }

        if (raw.StartsWith("/", StringComparison.Ordinal))
        {
            var composed = $"{request.Scheme}://{request.Host}{raw}";
            if (!forServerSideFetch)
            {
                return composed;
            }

            return Uri.TryCreate(composed, UriKind.Absolute, out var composedUri) &&
                IsAllowedForContext(request, composedUri, options, forServerSideFetch)
                ? composed
                : null;
        }

        if (LooksLikeLocalFilePath(raw)) return null;

        var based = $"{request.Scheme}://{request.Host}/{raw.TrimStart('/')}";
        if (!forServerSideFetch)
        {
            return based;
        }

        return Uri.TryCreate(based, UriKind.Absolute, out var basedUri) &&
            IsAllowedForContext(request, basedUri, options, forServerSideFetch)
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
        return IsAllowedFallbackUrl(request, absolute, options, DefaultResolver);
    }

    internal static bool IsAllowedFallbackUrl(
        HttpRequest request,
        Uri absolute,
        WebClientSourceFallbackOptions options,
        IWebClientHostAddressResolver resolver)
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

        return !options.RequireSameHost || IsSameHostTarget(request, absolute, options, resolver);
    }

    /// <summary>
    /// The grounded server-side rule using this builder's resolver. The
    /// gateway fetch path calls it for the initial URL and every redirect hop.
    /// </summary>
    public bool IsAllowedForServerFetch(
        HttpRequest request,
        Uri absolute,
        WebClientSourceFallbackOptions options)
    {
        return IsAllowedFallbackUrl(request, absolute, options, _resolver);
    }

    private bool IsAllowedForContext(
        HttpRequest request,
        Uri absolute,
        WebClientSourceFallbackOptions options,
        bool forServerSideFetch)
    {
        return forServerSideFetch
            ? IsAllowedForServerFetch(request, absolute, options)
            : IsAllowedBrowserUrl(request, absolute, options);
    }

    private static bool IsAllowedBrowserUrl(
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

        return !options.RequireSameHost || HostMatches(request.Host.ToString(), absolute);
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
        WebClientSourceFallbackOptions options,
        IWebClientHostAddressResolver resolver)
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

        // The target port must also be the port the request actually arrived
        // on. The shipped hosting models (in-process IIS per web.config and
        // standalone Kestrel) both report the real binding port in
        // Connection.LocalPort. A trusted proxy rewrites Host/scheme but not
        // the connection endpoint, so for a request that actually arrived
        // from a known proxy the forwarded port cannot be compared with the
        // internal arrival port and this check is skipped. A direct client
        // on the same deployment keeps its raw Host and keeps the check.
        // LocalPort 0 means the transport did not report a port (for example
        // in-memory test servers), so there is nothing to compare against.
        if (!IsFromKnownProxy(request, options))
        {
            var localPort = request.HttpContext.Connection.LocalPort;
            if (localPort > 0 && absolute.Port != localPort)
            {
                return false;
            }
        }

        return IsRequestHostGrounded(request, options.HostFilteringAllowedHosts, resolver);
    }

    private static bool IsFromKnownProxy(
        HttpRequest request,
        WebClientSourceFallbackOptions options)
    {
        if (!options.ForwardedProxyEnabled)
        {
            return false;
        }

        var remote = request.HttpContext.Items.TryGetValue(OriginalRemoteIpAddressItemKey, out var original) &&
            original is IPAddress originalAddress
            ? originalAddress
            : request.HttpContext.Connection.RemoteIpAddress;
        if (remote is null)
        {
            return false;
        }

        var normalizedRemote = NormalizeAddress(remote);
        return options.ForwardedProxyKnownProxies.Any(entry =>
            IPAddress.TryParse(entry.Trim(), out var proxy) &&
            NormalizeAddress(proxy).Equals(normalizedRemote));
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

    private static bool IsRequestHostGrounded(
        HttpRequest request,
        string[] hostFilteringAllowedHosts,
        IWebClientHostAddressResolver resolver)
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

        if (IPAddress.TryParse(requestHost, out var requestIp))
        {
            if (IPAddress.IsLoopback(requestIp))
            {
                return IPAddress.IsLoopback(local);
            }

            return NormalizeAddress(requestIp).Equals(NormalizeAddress(local));
        }

        // A DNS host name is grounded when it resolves to the connection's
        // local endpoint or to any address assigned to this machine. A name
        // that resolves elsewhere (or not at all) is refused. Resolution is
        // cached briefly by the resolver; the fetch itself re-resolves, so a
        // DNS answer change between check and fetch remains a residual -
        // every redirect hop re-runs this grounded check before fetching.
        var resolved = resolver.ResolveHost(requestHost);
        if (resolved.Length == 0)
        {
            return false;
        }

        var localAddresses = resolver.GetLocalAddresses();
        return resolved.Any(resolvedAddress =>
        {
            var normalized = NormalizeAddress(resolvedAddress);
            return normalized.Equals(NormalizeAddress(local)) ||
                localAddresses.Any(localAddress => normalized.Equals(NormalizeAddress(localAddress)));
        });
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

        // A leading "*." is a suffix wildcard on a dot boundary, as in
        // ASP.NET Core host filtering: "*.example.org" grounds
        // "odv.example.org" but neither "example.org" itself nor
        // "example.org.evil" / "evilexample.org".
        if (normalized.StartsWith("*.", StringComparison.Ordinal))
        {
            var suffix = normalized[1..];
            var hostPart = suffix;
            var portIndex = hostPart.LastIndexOf(':');
            if (portIndex > 0 && int.TryParse(hostPart[(portIndex + 1)..], out _))
            {
                hostPart = hostPart[..portIndex];
            }

            return requestHost.Length > hostPart.Length &&
                requestHost.EndsWith(hostPart, StringComparison.OrdinalIgnoreCase);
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
