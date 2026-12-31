using Microsoft.AspNetCore.Http.Features;
using Microsoft.AspNetCore.ResponseCompression;
using Microsoft.AspNetCore.WebUtilities;
using Microsoft.Extensions.FileProviders;
using Microsoft.Extensions.Options;
using System.Buffers.Binary;
using System.Diagnostics.CodeAnalysis;
using System.Text;
using System.Text.Json;
using NLog.Web;
using ODVGateway.Models;
using ODVGateway.Options;
using ODVGateway.Services;

// Default CSP is restrictive but allows the inline bootstrap script injected by
// OpenDocViewerIndexRenderer, the inline styles used by GatewayHtml.StatusPage,
// and the same-origin OpenDocViewer dist files. Deployments can override the
// entire policy via ODVGateway:contentSecurityPolicy in appsettings.json.
// WebAssembly compilation enables the viewer's opt-in OCR and pdf.js decoders;
// wasm-unsafe-eval does not enable JavaScript eval/new Function.
//
// blob: is required in frame-src and connect-src by the viewer's PDF print
// path. frame-src: printPdfBlob loads the generated PDF blob in a hidden
// iframe and calls contentWindow.print(); without blob: the frame is blocked,
// the probe throws cross-origin, and the print flow dies silently
// ("Förbereder utskrift 100 %", then nothing) — reproduced and verified
// against a simulated WebClient handoff 2026-09-15. frame-src must be
// explicit: when absent it falls back to default-src, which blocks blob:.
// connect-src: the viewer's external PDF worker fetches the page images'
// blob: URLs, and a dedicated worker obeys the CSP served on its own script
// response — which this middleware stamps on every response. Without blob:
// the worker path degrades silently to the main thread (a logged warning,
// slower prints). The generated PDF blob itself is never fetched.
const string DefaultContentSecurityPolicy =
    "default-src 'self'; " +
    "script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval'; " +
    "style-src 'self' 'unsafe-inline'; " +
    "img-src 'self' data: blob:; " +
    "connect-src 'self' blob:; " +
    "font-src 'self'; " +
    "media-src 'self'; " +
    "object-src 'self'; " +
    "worker-src 'self' blob:; " +
    "frame-src 'self' blob:; " +
    "frame-ancestors 'self'; " +
    "base-uri 'self'; " +
    "form-action 'self'";

const string CorrelationIdItemKey = "ODVGateway.CorrelationId";

var builder = WebApplication.CreateBuilder(args);

builder.Logging.ClearProviders();
builder.Host.UseNLog();

var startupOptions = builder.Configuration
    .GetSection(ODVGatewayOptions.SectionName)
    .Get<ODVGatewayOptions>() ?? new ODVGatewayOptions();

ValidateTrustedSourceRootConfiguration(startupOptions, builder.Environment.ContentRootPath);

builder.WebHost.ConfigureKestrel(options =>
{
    options.AddServerHeader = false;
    options.Limits.MaxRequestBodySize = GetMaxPrepBodyBytes(startupOptions);
});

// web.config hosts the app in-process in IIS, where Kestrel's limit is not the
// active one. IISServerOptions.MaxRequestBodySize defaults to 30,000,000 bytes,
// so without this the /prep cap would silently drop under IIS despite
// maxPrepBodyBytes and web.config maxAllowedContentLength allowing 50 MiB.
builder.Services.Configure<IISServerOptions>(options =>
{
    options.MaxRequestBodySize = GetMaxPrepBodyBytes(startupOptions);
});

builder.Services.Configure<ODVGatewayOptions>(
    builder.Configuration.GetSection(ODVGatewayOptions.SectionName));
builder.Services.PostConfigure<ODVGatewayOptions>(options =>
{
    options.RemoveDuplicateListEntries();
    // Snapshot the host-filtering list for the WebClient same-host rule. Read
    // here (not above with startupOptions) so host-added configuration
    // sources are included; ConfigurationManager is live.
    options.WebClientSourceFallback.SetHostFilteringAllowedHosts(
        WebClientFallbackUrlBuilder.ParseHostFilteringAllowedHosts(builder.Configuration["AllowedHosts"]));
    options.WebClientSourceFallback.SetForwardedProxy(
        startupOptions.ForwardedProxy.Enabled, startupOptions.ForwardedProxy.KnownProxies);
});
builder.Services.AddSingleton<ContentTypeMapper>();
builder.Services.AddSingleton<GatewaySessionStore>();
builder.Services.AddSingleton<DirectSourceFileResolver>();
builder.Services.AddSingleton<WebClientHandoffGuard>();
builder.Services.AddSingleton<OpenDocViewerDistResolver>();
builder.Services.AddSingleton<OpenDocViewerBundleFactory>();
builder.Services.AddSingleton<OpenDocViewerIndexRenderer>();
builder.Services.AddSingleton<WebClientSourceProxyLimiter>();
builder.Services.AddSingleton<WebClientFallbackUrlBuilder>();
// The gateway sets the session Cookie header manually per request. Cookies
// from the upstream must never be stored in a shared CookieContainer, and
// redirects are followed manually so every hop passes the host rule before
// the Cookie header is attached.
builder.Services.AddHttpClient(GatewayHttpClientNames.RemoteInline)
    .ConfigurePrimaryHttpMessageHandler(() => new SocketsHttpHandler
    {
        UseCookies = false,
        AllowAutoRedirect = false
    });

builder.Services.Configure<FormOptions>(options =>
{
    options.ValueLengthLimit = ClampFormValueLengthLimitBytes(GetMaxPrepBodyBytes(startupOptions));
    options.MultipartBodyLengthLimit = 64L * 1024L * 1024L;
});
builder.Services.AddResponseCompression(options =>
{
    options.EnableForHttps = true;
    options.MimeTypes = ResponseCompressionDefaults.MimeTypes.Concat(
    [
        "application/json"
    ]);
});

var app = builder.Build();

if (startupOptions.ForwardedProxy.Enabled)
{
    // Capture the connection's own remote address before forwarded-header
    // processing replaces it with the forwarded client address, so the
    // WebClient same-host rule can tell a proxy-supplied Host from a direct
    // client's raw Host.
    app.Use(async (context, next) =>
    {
        context.Items[WebClientFallbackUrlBuilder.OriginalRemoteIpAddressItemKey] =
            context.Connection.RemoteIpAddress;
        await next();
    });
    app.UseForwardedHeaders(ForwardedProxyConfiguration.CreateOptions(startupOptions.ForwardedProxy));
}

var distResolver = app.Services.GetRequiredService<OpenDocViewerDistResolver>();
var distPath = distResolver.ResolveDistPath();

// The official application version (<Version> in Directory.Build.props),
// resolved once at startup and reused by every /health answer. This is the
// application version, not the OMP artifact version in omp-components.json.
var gatewayVersion = GatewayVersion.Value;

LogProductionCompatibilityWarnings(
    app.Logger,
    startupOptions,
    app.Services.GetRequiredService<WebClientHandoffGuard>().GetInitiatorConfigurationStatus(),
    WebClientFallbackUrlBuilder.ParseHostFilteringAllowedHosts(app.Configuration["AllowedHosts"]));

var correlationLoggerFactory = app.Services.GetRequiredService<ILoggerFactory>();

// Request correlation middleware. Runs first so every downstream log entry and
// response carries the same X-Correlation-ID. A valid client-supplied id
// (non-empty, at most 128 HTTP token characters) is reused, otherwise a new id
// is generated.
app.Use(async (context, next) =>
{
    var correlationId = context.Request.Headers["X-Correlation-ID"].ToString();
    if (!IsValidCorrelationId(correlationId))
    {
        correlationId = Guid.NewGuid().ToString("N");
    }

    context.Items[CorrelationIdItemKey] = correlationId;
    context.Response.Headers["X-Correlation-ID"] = correlationId;

    using (correlationLoggerFactory
        .CreateLogger("ODVGateway.Correlation")
        .BeginScope(new Dictionary<string, object?> { ["CorrelationId"] = correlationId }))
    {
        await next(context);
    }
});

app.UseExceptionHandler(errorApp =>
{
    errorApp.Run(async context =>
    {
        // The exception handler clears response headers before running this
        // branch, so restore the correlation id and the security headers that
        // the normal pipeline stamps.
        if (context.Items.TryGetValue(CorrelationIdItemKey, out var correlationIdValue) &&
            correlationIdValue is string correlationId)
        {
            context.Response.Headers["X-Correlation-ID"] = correlationId;
        }

        ApplySecurityHeaders(
            context.Response,
            startupOptions.ContentSecurityPolicy ?? DefaultContentSecurityPolicy);
        context.Response.StatusCode = StatusCodes.Status500InternalServerError;
        context.Response.ContentType = "text/plain";
        await context.Response.WriteAsync("An unexpected error occurred.");
    });
});
app.UseStatusCodePages();

app.UseResponseCompression();

app.Use(async (context, next) =>
{
    ApplySecurityHeaders(
        context.Response,
        startupOptions.ContentSecurityPolicy ?? DefaultContentSecurityPolicy);
    await next(context);
});

if (!string.IsNullOrWhiteSpace(distPath))
{
    // Minimal-host routing selects mapped endpoints before this middleware;
    // StaticFileMiddleware skips them, so /index.html still reaches RenderViewerAsync.
    app.UseStaticFiles(new StaticFileOptions
    {
        FileProvider = new PhysicalFileProvider(distPath),
        OnPrepareResponse = context =>
        {
            if (context.File.Name.Equals("index.html", StringComparison.OrdinalIgnoreCase) ||
                context.File.Name.Equals("odv.config.js", StringComparison.OrdinalIgnoreCase) ||
                context.File.Name.Equals("odv.site.config.js", StringComparison.OrdinalIgnoreCase))
            {
                context.Context.Response.Headers.CacheControl = "no-store";
                return;
            }

            context.Context.Response.Headers.CacheControl = "public, max-age=31536000, immutable";
        }
    });
}

app.MapGet("/health", (
    OpenDocViewerDistResolver resolver,
    GatewaySessionStore sessions,
    WebClientHandoffGuard handoffGuard,
    IOptionsMonitor<ODVGatewayOptions> options) =>
{
    var currentOptions = options.CurrentValue;
    var initiatorStatus = handoffGuard.GetInitiatorConfigurationStatus();
    var resolvedDistPath = resolver.ResolveDistPath();
    var exposeDistPath = currentOptions.ExposeOpenDocViewerDistPathInHealth;
    var distAvailable = !string.IsNullOrWhiteSpace(resolvedDistPath);
    // Follow the ASP.NET Core health-check convention: a degraded service answers
    // 503 so status-code-based monitors see the truth, not just the payload.
    return Results.Json(new
    {
        status = distAvailable ? "ok" : "degraded",
        version = gatewayVersion,
        openDocViewerDistPath = exposeDistPath ? resolvedDistPath : null,
        openDocViewerDistAvailable = distAvailable,
        requireExplicitOpenDocViewerDistPath = currentOptions.RequireExplicitOpenDocViewerDistPath,
        activeSessions = sessions.Count,
        maxConcurrentSessions = sessions.MaxConcurrentSessions,
        sessionCapacityRejections = sessions.CapacityRejectedCount,
        useBundleUrlHandoff = currentOptions.UseBundleUrlHandoff,
        maxSourcePackFrameBytes = GetMaxSourcePackFrameBytes(currentOptions),
        maxSourceProxyBytes = GetMaxSourceProxyBytes(currentOptions),
        sourcePackStreamBufferBytes = GetSourcePackStreamBufferBytes(currentOptions),
        directSourceFiles = new
        {
            enabled = currentOptions.TrustClientFilePath,
            trustedSourceRootCount = currentOptions.TrustedSourceRoots
                .Count(root => !string.IsNullOrWhiteSpace(root))
        },
        webClientHandoff = new
        {
            allowedInitiatorCount = initiatorStatus.ValidCount,
            invalidInitiatorCount = initiatorStatus.InvalidEntries.Count,
            initiatorListFailsClosed = initiatorStatus.FailsClosed,
            currentOptions.WebClientHandoff.AllowMissingInitiatorHeaders,
            rejectedCount = handoffGuard.RejectedCount
        },
        webClientSourceFallback = new
        {
            currentOptions.WebClientSourceFallback.Enabled,
            currentOptions.WebClientSourceFallback.RequireSameHost,
            currentOptions.WebClientSourceFallback.UseFilePathUrlWhenDirectFileMissing,
            currentOptions.WebClientSourceFallback.UseWhenDirectFileMissing,
            currentOptions.WebClientSourceFallback.ProxyThroughGateway,
            currentOptions.WebClientSourceFallback.ProxyThroughGatewayAboveSourceCount,
            currentOptions.WebClientSourceFallback.ProxyMaxConcurrency,
            HostFilteringUnrestricted = WebClientFallbackUrlBuilder.IsHostFilteringUnrestricted(
                currentOptions.WebClientSourceFallback.HostFilteringAllowedHosts)
        },
        inlineSources = new
        {
            currentOptions.InlineSources.Enabled,
            currentOptions.InlineSources.MaxFileBytes,
            currentOptions.InlineSources.MaxTotalBytes,
            currentOptions.InlineSources.Extensions
        },
        remoteInlineSources = new
        {
            currentOptions.RemoteInlineSources.Enabled,
            currentOptions.RemoteInlineSources.RequireSameHost,
            currentOptions.RemoteInlineSources.MaxCount,
            currentOptions.RemoteInlineSources.MaxFileBytes,
            currentOptions.RemoteInlineSources.MaxTotalBytes,
            currentOptions.RemoteInlineSources.MaxConcurrency,
            currentOptions.RemoteInlineSources.RequestTimeoutMs,
            currentOptions.RemoteInlineSources.RetryCount,
            currentOptions.RemoteInlineSources.RetryBaseDelayMs,
            currentOptions.RemoteInlineSources.Extensions
        }
    }, statusCode: distAvailable ? StatusCodes.Status200OK : StatusCodes.Status503ServiceUnavailable);
});

app.MapPost("/prep", async (
    HttpRequest request,
    GatewaySessionStore sessions,
    IOptionsMonitor<ODVGatewayOptions> options,
    WebClientHandoffGuard handoffGuard,
    ILoggerFactory loggerFactory,
    CancellationToken cancellationToken) =>
{
    request.HttpContext.Response.Headers.CacheControl = "no-store";
    var logger = loggerFactory.CreateLogger("ODVGateway.Prep");
    var handoffResult = handoffGuard.Validate(request);
    if (!handoffResult.IsAllowed)
    {
        return RejectInvalidHandoff(logger, "prep", handoffResult);
    }

    var maxPrepBodyBytes = GetMaxPrepBodyBytes(options.CurrentValue);
    if (request.ContentLength is long contentLength && contentLength > maxPrepBodyBytes)
    {
        return RejectOversizedPrepPayload(logger, ex: null, contentLength, maxPrepBodyBytes);
    }

    WebClientPrepRequest prep;
    try
    {
        prep = await WebClientPrepReader.ReadAsync(
            request,
            maxPrepBodyBytes,
            cancellationToken);
    }
    catch (BadHttpRequestException ex) when (ex.StatusCode == StatusCodes.Status413PayloadTooLarge)
    {
        return RejectOversizedPrepPayload(logger, ex, contentLength: null, maxPrepBodyBytes);
    }
    catch (InvalidDataException ex)
    {
        return RejectInvalidPrepPayload(logger, ex);
    }
    catch (JsonException ex)
    {
        return RejectInvalidPrepPayload(logger, ex);
    }

    var storeResult = sessions.Store(prep);
    if (!storeResult.IsStored)
    {
        logger.LogWarning(
            "Rejected /prep because the gateway session store is at capacity. ActiveSessions={ActiveSessions}, MaxConcurrentSessions={MaxConcurrentSessions}",
            sessions.Count,
            sessions.MaxConcurrentSessions);
        return Results.Json(
            new
            {
                error = "The gateway session store is at capacity. Retry after existing sessions expire or increase ODVGateway:maxConcurrentSessions.",
                maxConcurrentSessions = sessions.MaxConcurrentSessions
            },
            statusCode: StatusCodes.Status429TooManyRequests);
    }

    var session = storeResult.Session!;
    logger.LogInformation(
        "Prepared ODVGateway session with {DocumentCount} documents and {FileCount} files.",
        session.Prep.PortableDocuments.Count,
        session.SourceFiles.Count);

    return Results.Json(new
    {
        ok = true,
        sessionKey = session.SessionKey,
        documents = session.Prep.PortableDocuments.Count,
        files = session.SourceFiles.Count,
        expiresUtc = session.ExpiresUtc
    });
});

app.MapGet("/", RenderViewerAsync);
app.MapGet("/index.html", RenderViewerAsync);

app.MapGet("/bundle/{sessionKey}", async (
    HttpContext context,
    string sessionKey,
    GatewaySessionStore sessions,
    OpenDocViewerBundleFactory bundleFactory,
    ILoggerFactory loggerFactory,
    CancellationToken cancellationToken) =>
{
    var logger = loggerFactory.CreateLogger("ODVGateway.Bundle");
    if (!sessions.TryGet(sessionKey, out var session))
    {
        logger.LogWarning("No prepared gateway session found for bundle request.");
        return Results.NotFound(new { error = "Gateway session was not found or has expired." });
    }

    context.Response.Headers.CacheControl = "no-store";
    var bundle = await bundleFactory.CreateAsync(context.Request, session, sessionData: null, cancellationToken);
    ApplyBundleDiagnosticsHeaders(context, bundle);
    return Results.Json(bundle);
});

app.MapMethods("/source/{sessionKey}/{fileIndex:int}", ["GET", "HEAD"], async (
    HttpContext httpContext,
    string sessionKey,
    int fileIndex,
    GatewaySessionStore sessions,
    ContentTypeMapper contentTypes,
    IOptionsMonitor<ODVGatewayOptions> options,
    DirectSourceFileResolver directSources,
    IHttpClientFactory httpClientFactory,
    WebClientSourceProxyLimiter sourceProxyLimiter,
    WebClientFallbackUrlBuilder fallbackUrlBuilder,
    ILoggerFactory loggerFactory,
    CancellationToken cancellationToken) =>
{
    var logger = loggerFactory.CreateLogger("ODVGateway.Source");
    if (!TryResolveSessionSource(sessions, sessionKey, fileIndex, out var session, out var source, out var resolutionError))
    {
        return resolutionError;
    }

    if (directSources.TryResolve(source, out var directSource))
    {
        var cacheControl = options.CurrentValue.SourceCacheControl;
        if (!string.IsNullOrWhiteSpace(cacheControl))
        {
            httpContext.Response.Headers.CacheControl = cacheControl;
        }

        try
        {
            return Results.File(
                directSources.OpenRead(directSource),
                contentTypes.GetContentType(source.Extension),
                source.DisplayName,
                enableRangeProcessing: true);
        }
        catch (UnauthorizedAccessException ex)
        {
            // FileInfo.Exists succeeds on attributes alone, so a file whose
            // data reads are denied still resolves here and fails only when
            // it is opened. Answer 403 (not the generic 500 and not 404: the
            // gateway is configured to serve this path but the OS refused).
            logger.LogWarning(
                ex,
                "Direct source file could not be read. Index={FileIndex}, HasClientFilePath={HasClientFilePath}",
                fileIndex,
                !string.IsNullOrWhiteSpace(source.FilePath));
            return Results.StatusCode(StatusCodes.Status403Forbidden);
        }
        catch (IOException ex)
        {
            // A sharing violation (locked file) or a file removed between the
            // resolver's metadata check and OpenRead arrives as IOException.
            logger.LogWarning(
                ex,
                "Direct source file could not be read. Index={FileIndex}, HasClientFilePath={HasClientFilePath}",
                fileIndex,
                !string.IsNullOrWhiteSpace(source.FilePath));
            if (ex is FileNotFoundException or DirectoryNotFoundException)
            {
                return Results.NotFound(new
                {
                    error = "Prepared source file was not found.",
                    fileIndex,
                    displayName = source.DisplayName
                });
            }

            return Results.Json(
                new
                {
                    error = "Prepared source file could not be read.",
                    fileIndex,
                    displayName = source.DisplayName
                },
                statusCode: StatusCodes.Status503ServiceUnavailable);
        }
    }

    var proxyUrl = fallbackUrlBuilder.BuildFallbackUrl(
        httpContext.Request,
        session.SessionKey,
        source,
        options.CurrentValue.WebClientSourceFallback).Url;
    if (proxyUrl is not null && WebClientSourceFallbackPolicy.ShouldProxy(options.CurrentValue, session.SourceFiles.Count))
    {
        using var sourceProxyLease = await sourceProxyLimiter.WaitAsync(cancellationToken);
        return await ProxyWebClientSourceAsync(
            httpContext,
            session,
            source,
            proxyUrl,
            contentTypes,
            options.CurrentValue,
            httpClientFactory,
            fallbackUrlBuilder,
            logger,
            cancellationToken);
    }

    if (!options.CurrentValue.TrustClientFilePath)
    {
        logger.LogWarning("Direct file path access is disabled for the requested gateway session.");
        return Results.StatusCode(StatusCodes.Status403Forbidden);
    }

    logger.LogWarning(
        "Prepared source file was not found. Index={FileIndex}, HasClientFilePath={HasClientFilePath}",
        fileIndex,
        !string.IsNullOrWhiteSpace(source.FilePath));
    return Results.NotFound(new
    {
        error = "Prepared source file was not found.",
        fileIndex,
        displayName = source.DisplayName
    });
});

app.MapGet("/source-pack/{sessionKey}", async (    HttpContext httpContext,
    string sessionKey,
    GatewaySessionStore sessions,
    ContentTypeMapper contentTypes,
    IOptionsMonitor<ODVGatewayOptions> options,
    DirectSourceFileResolver directSources,
    IHttpClientFactory httpClientFactory,
    WebClientFallbackUrlBuilder fallbackUrlBuilder,
    WebClientSourceProxyLimiter sourceProxyLimiter,
    ILoggerFactory loggerFactory,
    CancellationToken cancellationToken) =>
{
    var logger = loggerFactory.CreateLogger("ODVGateway.SourcePack");
    if (!sessions.TryGet(sessionKey, out var session))
    {
        return Results.NotFound(new { error = "Gateway session was not found or has expired." });
    }

    var response = httpContext.Response;
    response.Headers.CacheControl = "no-store";
    response.Headers["X-ODVGateway-Source-Pack"] = "odvsp1";
    response.Headers["X-ODVGateway-Source-Count"] =
        session.SourceFiles.Count.ToString(System.Globalization.CultureInfo.InvariantCulture);
    response.ContentType = "application/vnd.opendocviewer.source-pack";

    await WriteSourcePackAsync(
        httpContext.Request,
        response,
        session,
        contentTypes,
        options.CurrentValue,
        directSources,
        httpClientFactory,
        fallbackUrlBuilder,
        sourceProxyLimiter,
        logger,
        cancellationToken);

    return Results.Empty;
});

app.Run();

return 0;

static async Task<IResult> RenderViewerAsync(
    HttpContext context,
    GatewaySessionStore sessions,
    OpenDocViewerBundleFactory bundleFactory,
    OpenDocViewerIndexRenderer renderer,
    IOptionsMonitor<ODVGatewayOptions> options,
    WebClientHandoffGuard handoffGuard,
    ILoggerFactory loggerFactory,
    CancellationToken cancellationToken)
{
    var logger = loggerFactory.CreateLogger("ODVGateway.Viewer");
    if (HasBundleUrlQuery(context.Request))
    {
        var handoffResult = handoffGuard.Validate(context.Request);
        if (!handoffResult.IsAllowed)
        {
            return RejectInvalidHandoff(
                logger, "viewer-bundle-query", handoffResult, OmpThemePreference.ReadMode(context.Request));
        }

        return await renderer.RenderAsync(context, bundle: null, cancellationToken);
    }

    var sessionDataToken = context.Request.Query["sessiondata"].ToString();
    if (!string.IsNullOrWhiteSpace(sessionDataToken))
    {
        var handoffResult = handoffGuard.Validate(context.Request);
        if (!handoffResult.IsAllowed)
        {
            return RejectInvalidHandoff(
                logger, "viewer-sessiondata", handoffResult, OmpThemePreference.ReadMode(context.Request));
        }
    }

    if (string.IsNullOrWhiteSpace(sessionDataToken))
    {
        if (options.CurrentValue.AllowOpenDocViewerFallbackWithoutSession)
        {
            return await renderer.RenderAsync(context, bundle: null, cancellationToken);
        }

        return GatewayHtml.StatusPage(
            "ODVGateway",
            "The gateway is running, but no WebClient sessiondata query parameter was supplied.",
            StatusCodes.Status400BadRequest,
            OmpThemePreference.ReadMode(context.Request));
    }

    WebClientSessionData sessionData;
    try
    {
        sessionData = WebClientSessionDataDecoder.Decode(sessionDataToken);
    }
    catch (InvalidDataException ex)
    {
        return RejectInvalidSessionData(logger, ex, OmpThemePreference.ReadMode(context.Request));
    }
    catch (JsonException ex)
    {
        return RejectInvalidSessionData(logger, ex, OmpThemePreference.ReadMode(context.Request));
    }
    catch (FormatException ex)
    {
        return RejectInvalidSessionData(logger, ex, OmpThemePreference.ReadMode(context.Request));
    }
    catch (ArgumentException ex)
    {
        return RejectInvalidSessionData(logger, ex, OmpThemePreference.ReadMode(context.Request));
    }

    var handoffLookupKey = SessionKeyFactory.CreateHandoffLookupKey(sessionData);
    var prepWait = TimeSpan.FromMilliseconds(Math.Clamp(options.CurrentValue.PrepHandoffWaitMilliseconds, 0, 30000));
    var waitStarted = DateTimeOffset.UtcNow;
    var session = await sessions.WaitForHandoffLookupKeyAsync(handoffLookupKey, prepWait, cancellationToken);
    var waitedMs = (int)(DateTimeOffset.UtcNow - waitStarted).TotalMilliseconds;
    if (session is not null && waitedMs >= 50)
    {
        logger.LogInformation(
            "Viewer request waited for its prepared gateway session. WaitedMs={WaitedMs}",
            waitedMs);
    }

    if (session is null)
    {
        logger.LogWarning(
            "No prepared gateway session found for decoded WebClient sessiondata. WaitedMs={WaitedMs}",
            waitedMs);
        return GatewayHtml.StatusPage(
            "Prepared ODVGateway session was not found",
            "The viewer was opened without a matching /prep call, or the in-memory gateway session has expired. Open the document from WebClient again.",
            StatusCodes.Status404NotFound,
            OmpThemePreference.ReadMode(context.Request));
    }

    if (options.CurrentValue.UseBundleUrlHandoff)
    {
        // The security middleware stamps Referrer-Policy: no-referrer on every response, and a
        // browser applies a redirect's Referrer-Policy to the request that follows it. The
        // follow-up GET ?bundleUrl=... then arrived without Referer, so the handoff guard
        // rejected the gateway's own redirect whenever allowedInitiatorUrls was configured
        // (measured 2026-09-10 against a real WebClient handoff). Keep the WebClient initiator
        // visible to the same-origin viewer request; a cross-origin destination still receives
        // only the origin, which is all a host-only allowlist entry needs.
        context.Response.Headers["Referrer-Policy"] = "strict-origin-when-cross-origin";
        return Results.Redirect(BuildViewerBundleUrl(context.Request, session));
    }

    var bundle = await bundleFactory.CreateAsync(context.Request, session, sessionData, cancellationToken);
    return await renderer.RenderAsync(context, bundle, cancellationToken);
}

static bool HasBundleUrlQuery(HttpRequest request)
{
    return request.Query.ContainsKey("bundleurl")
        || request.Query.ContainsKey("bundleUrl")
        || request.Query.ContainsKey("sessionurl")
        || request.Query.ContainsKey("sessionUrl");
}

static IResult RejectInvalidPrepPayload(ILogger logger, Exception ex)
{
    logger.LogWarning(ex, "Rejected invalid WebClient prep payload.");
    return Results.BadRequest(new { error = "Invalid WebClient prep payload." });
}

static IResult RejectOversizedPrepPayload(
    ILogger logger,
    Exception? ex,
    long? contentLength,
    long maxBytes)
{
    if (ex is not null)
    {
        logger.LogWarning(
            ex,
            "Rejected /prep payload that exceeded the server body limit. MaxBytes={MaxBytes}",
            maxBytes);
    }
    else
    {
        logger.LogWarning(
            "Rejected /prep payload larger than the configured limit. ContentLength={ContentLength}, MaxBytes={MaxBytes}",
            contentLength,
            maxBytes);
    }

    return Results.Json(
        new { error = "WebClient prep payload is larger than the configured limit." },
        statusCode: StatusCodes.Status413PayloadTooLarge);
}

static void ApplySecurityHeaders(HttpResponse response, string contentSecurityPolicy)
{
    var headers = response.Headers;
    headers["X-Frame-Options"] = "SAMEORIGIN";
    headers["X-Content-Type-Options"] = "nosniff";
    headers["Referrer-Policy"] = "no-referrer";
    headers["X-Robots-Tag"] = "noindex";
    headers["Content-Security-Policy"] = contentSecurityPolicy;
}

static IResult RejectInvalidSessionData(ILogger logger, Exception ex, string? themeMode)
{
    logger.LogWarning(ex, "Could not decode WebClient sessiondata.");
    return GatewayHtml.StatusPage(
        "Invalid WebClient sessiondata",
        "The WebClient sessiondata query parameter could not be decoded. Open the document from WebClient again.",
        StatusCodes.Status400BadRequest,
        themeMode);
}

static IResult RejectInvalidHandoff(ILogger logger, string operation, HandoffGuardResult result, string? themeMode = null)
{
    logger.LogWarning(
        "Rejected ODVGateway handoff. Operation={Operation}, Reason={Reason}, Initiator={Initiator}",
        operation,
        result.Reason,
        result.Initiator);
    if (themeMode is null)
    {
        return Results.StatusCode(StatusCodes.Status403Forbidden);
    }

    return GatewayHtml.StatusPage(
        "ODVGateway handoff was rejected",
        result.Reason ?? "The request initiator is not allowed for ODVGateway handoff.",
        StatusCodes.Status403Forbidden,
        themeMode);
}

static string BuildViewerBundleUrl(HttpRequest request, GatewaySession session)
{
    var basePath = request.PathBase.HasValue ? request.PathBase.Value : string.Empty;
    var appRoot = string.IsNullOrWhiteSpace(basePath) ? "/" : $"{basePath}/";
    var bundlePath = $"{basePath}/bundle/{Uri.EscapeDataString(session.SessionKey)}";
    var absoluteBundleUrl = $"{request.Scheme}://{request.Host}{bundlePath}";
    var query = new Dictionary<string, string?>
    {
        ["bundleUrl"] = absoluteBundleUrl,
        ["odvDocs"] = session.Prep.PortableDocuments.Count.ToString(System.Globalization.CultureInfo.InvariantCulture),
        ["odvFiles"] = session.SourceFiles.Count.ToString(System.Globalization.CultureInfo.InvariantCulture)
    };

    return $"{appRoot}?{string.Join("&", query.Select(pair => $"{Uri.EscapeDataString(pair.Key)}={Uri.EscapeDataString(pair.Value ?? string.Empty)}"))}";
}

static void ApplyBundleDiagnosticsHeaders(HttpContext context, OpenDocViewerBundle bundle)
{
    var integration = bundle.Integration;
    context.Response.Headers["X-ODVGateway-Transport"] =
        Convert.ToString(integration.GetValueOrDefault("transport")) ?? string.Empty;
    context.Response.Headers["X-ODVGateway-Inline-Source-Count"] =
        Convert.ToString(integration.GetValueOrDefault("inlineSourceCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Inline-Source-Bytes"] =
        Convert.ToString(integration.GetValueOrDefault("inlineSourceBytes")) ?? "0";
    context.Response.Headers["X-ODVGateway-Remote-Inline-Source-Count"] =
        Convert.ToString(integration.GetValueOrDefault("remoteInlineSourceCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Remote-Inline-Source-Bytes"] =
        Convert.ToString(integration.GetValueOrDefault("remoteInlineSourceBytes")) ?? "0";
    context.Response.Headers["X-ODVGateway-Remote-Inline-Failure-Count"] =
        Convert.ToString(integration.GetValueOrDefault("remoteInlineFailureCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Remote-Inline-Max-Concurrency"] =
        Convert.ToString(integration.GetValueOrDefault("remoteInlineMaxConcurrency")) ?? "0";
    context.Response.Headers["X-ODVGateway-Remote-Inline-Max-Count"] =
        Convert.ToString(integration.GetValueOrDefault("remoteInlineMaxCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Remote-Inline-Max-Total-Bytes"] =
        Convert.ToString(integration.GetValueOrDefault("remoteInlineMaxTotalBytes")) ?? "0";
    context.Response.Headers["X-ODVGateway-Host-Gateway-Proxy-Source-Count"] =
        Convert.ToString(integration.GetValueOrDefault("hostGatewayProxySourceCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Host-Gateway-Proxy-Threshold"] =
        Convert.ToString(integration.GetValueOrDefault("hostGatewayProxyThreshold")) ?? "0";
    context.Response.Headers["X-ODVGateway-Host-Gateway-Proxy-Max-Concurrency"] =
        Convert.ToString(integration.GetValueOrDefault("hostGatewayProxyMaxConcurrency")) ?? "0";
    context.Response.Headers["X-ODVGateway-Bundle-Build-Ms"] =
        Convert.ToString(integration.GetValueOrDefault("gatewayBundleBuildMs")) ?? "0";
    context.Response.Headers["X-ODVGateway-Direct-Readable-Source-Count"] =
        Convert.ToString(integration.GetValueOrDefault("directReadableSourceCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Direct-Missing-Source-Count"] =
        Convert.ToString(integration.GetValueOrDefault("directMissingSourceCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Gateway-Source-Url-Count"] =
        Convert.ToString(integration.GetValueOrDefault("gatewaySourceUrlCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Host-Fallback-Source-Count"] =
        Convert.ToString(integration.GetValueOrDefault("hostFallbackSourceCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Host-FilePath-Url-Source-Count"] =
        Convert.ToString(integration.GetValueOrDefault("hostFilePathUrlSourceCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Host-Template-Url-Source-Count"] =
        Convert.ToString(integration.GetValueOrDefault("hostTemplateUrlSourceCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Page-Count-Hint-Count"] =
        Convert.ToString(integration.GetValueOrDefault("sourcePageCountHintCount")) ?? "0";
    context.Response.Headers["X-ODVGateway-Page-Count-Hint-Total"] =
        Convert.ToString(integration.GetValueOrDefault("sourcePageCountHintTotal")) ?? "0";
    context.Response.Headers["X-ODVGateway-Page-Count-Hint-Missing-Count"] =
        Convert.ToString(integration.GetValueOrDefault("sourcePageCountHintMissingCount")) ?? "0";
}

static async Task WriteSourcePackAsync(
    HttpRequest request,
    HttpResponse response,
    GatewaySession session,
    ContentTypeMapper contentTypes,
    ODVGatewayOptions options,
    DirectSourceFileResolver directSources,
    IHttpClientFactory httpClientFactory,
    WebClientFallbackUrlBuilder fallbackUrlBuilder,
    WebClientSourceProxyLimiter sourceProxyLimiter,
    ILogger logger,
    CancellationToken cancellationToken)
{
    await response.Body.WriteAsync(Encoding.ASCII.GetBytes("ODVSP1\n"), cancellationToken);

    foreach (var source in session.SourceFiles.OrderBy(file => file.Index))
    {
        cancellationToken.ThrowIfCancellationRequested();

        SourcePackPayload payload;
        try
        {
            payload = await ReadGatewaySourceBytesAsync(
                request,
                session,
                source,
                contentTypes,
                options,
                directSources,
                httpClientFactory,
                fallbackUrlBuilder,
                sourceProxyLimiter,
                logger,
                cancellationToken);
        }
        catch (HttpRequestException ex)
        {
            payload = BuildFailedSourcePackPayload(logger, session, source, contentTypes, ex);
        }
        catch (IOException ex)
        {
            payload = BuildFailedSourcePackPayload(logger, session, source, contentTypes, ex);
        }
        catch (InvalidOperationException ex)
        {
            payload = BuildFailedSourcePackPayload(logger, session, source, contentTypes, ex);
        }
        catch (ArgumentException ex)
        {
            payload = BuildFailedSourcePackPayload(logger, session, source, contentTypes, ex);
        }
        catch (NotSupportedException ex)
        {
            payload = BuildFailedSourcePackPayload(logger, session, source, contentTypes, ex);
        }
        catch (UnauthorizedAccessException ex)
        {
            payload = BuildFailedSourcePackPayload(logger, session, source, contentTypes, ex);
        }

        await WriteSourcePackFrameAsync(response, source, payload, cancellationToken);
    }

    await response.Body.WriteAsync(new byte[4], cancellationToken);
    await response.Body.FlushAsync(cancellationToken);
}

static async Task<SourcePackPayload> ReadGatewaySourceBytesAsync(
    HttpRequest request,
    GatewaySession session,
    GatewaySourceFile source,
    ContentTypeMapper contentTypes,
    ODVGatewayOptions options,
    DirectSourceFileResolver directSources,
    IHttpClientFactory httpClientFactory,
    WebClientFallbackUrlBuilder fallbackUrlBuilder,
    WebClientSourceProxyLimiter sourceProxyLimiter,
    ILogger logger,
    CancellationToken cancellationToken)
{
    if (directSources.TryResolve(source, out var directSource))
    {
        var maxFrameBytes = GetMaxSourcePackFrameBytes(options);
        if (directSource.Length > maxFrameBytes)
        {
            return new SourcePackPayload(
                Ok: false,
                Bytes: [],
                ContentType: contentTypes.GetContentType(source.Extension),
                Error: FormatSourcePackLimitExceededMessage(directSource.Length, maxFrameBytes));
        }

        // Read and validate the complete payload before WriteSourcePackFrameAsync
        // commits its header. A late read failure can then become an ok:false frame
        // instead of corrupting the framing for every file that follows.
        await using var sourceStream = directSources.OpenRead(directSource);
        var bytes = await ReadSourcePackBytesWithLimitAsync(
            sourceStream,
            maxFrameBytes,
            directSource.Length,
            GetSourcePackStreamBufferBytes(options),
            cancellationToken);
        return new SourcePackPayload(
            Ok: true,
            Bytes: bytes,
            ContentType: contentTypes.GetContentType(source.Extension),
            Error: null);
    }

    var proxyUrl = fallbackUrlBuilder.BuildFallbackUrl(
        request,
        session.SessionKey,
        source,
        options.WebClientSourceFallback).Url;
    if (proxyUrl is null)
    {
        return new SourcePackPayload(
            Ok: false,
            Bytes: [],
            ContentType: contentTypes.GetContentType(source.Extension),
            Error: "No gateway source path or WebClient fallback URL was available.");
    }

    using var sourceProxyLease = await sourceProxyLimiter.WaitAsync(cancellationToken);
    return await FetchWebClientSourceBytesAsync(
        request,
        session,
        source,
        proxyUrl,
        contentTypes,
        options,
        httpClientFactory,
        fallbackUrlBuilder,
        logger,
        cancellationToken);
}

static SourcePackPayload BuildFailedSourcePackPayload(
    ILogger logger,
    GatewaySession session,
    GatewaySourceFile source,
    ContentTypeMapper contentTypes,
    Exception ex)
{
    logger.LogWarning(
        ex,
        "Could not write source pack frame. Index={FileIndex}, ExceptionType={ExceptionType}, ExceptionMessage={ExceptionMessage}",
        source.Index,
        ex.GetType().Name,
        ex.Message);
    return new SourcePackPayload(
        Ok: false,
        Bytes: [],
        ContentType: contentTypes.GetContentType(source.Extension),
        Error: "The gateway could not read the source file.");
}

static async Task<SourcePackPayload> FetchWebClientSourceBytesAsync(
    HttpRequest incomingRequest,
    GatewaySession session,
    GatewaySourceFile source,
    string sourceUrl,
    ContentTypeMapper contentTypes,
    ODVGatewayOptions options,
    IHttpClientFactory httpClientFactory,
    WebClientFallbackUrlBuilder fallbackUrlBuilder,
    ILogger logger,
    CancellationToken cancellationToken)
{
    var remoteOptions = options.RemoteInlineSources;
    var maxFrameBytes = GetMaxSourcePackFrameBytes(options);
    var maxAttempts = Math.Max(1, remoteOptions.RetryCount + 1);
    var client = httpClientFactory.CreateClient(GatewayHttpClientNames.RemoteInline);
    var sourceUri = TryParseAbsoluteHttpUri(sourceUrl, out var parsedSourceUri)
        ? parsedSourceUri
        : null;
    if (sourceUri is null)
    {
        return new SourcePackPayload(
            Ok: false,
            Bytes: [],
            ContentType: contentTypes.GetContentType(source.Extension),
            Error: "WebClient source URL was not an absolute HTTP URL.");
    }

    var cookieHeader = BuildWebClientCookieHeader(
        session.Prep.AspxAuth,
        remoteOptions.AspxAuthCookieNames,
        session.Prep.SessionId,
        remoteOptions.SessionCookieNames);

    for (var attempt = 1; attempt <= maxAttempts; attempt += 1)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromMilliseconds(Math.Max(250, remoteOptions.RequestTimeoutMs)));

        try
        {
            var fetch = await SendRemoteSourceFetchAsync(
                client,
                incomingRequest,
                sourceUri,
                cookieHeader,
                options,
                fallbackUrlBuilder,
                timeout.Token);
            if (fetch.Error is not null)
            {
                logger.LogWarning(
                    "WebClient source pack fetch refused. Index={FileIndex}, Attempt={Attempt}, Source={SourceEndpoint}, Reason={Reason}",
                    source.Index,
                    attempt,
                    GatewayLogNames.ConfiguredWebClientSource,
                    fetch.Error);
                return new SourcePackPayload(
                    Ok: false,
                    Bytes: [],
                    ContentType: contentTypes.GetContentType(source.Extension),
                    Error: fetch.Error);
            }

            using var response = fetch.Response!;
            if (!response.IsSuccessStatusCode)
            {
                var statusCode = (int)response.StatusCode;
                logger.LogWarning(
                    "WebClient source pack fetch failed. Index={FileIndex}, Attempt={Attempt}, Status={StatusCode}, Source={SourceEndpoint}",
                    source.Index,
                    attempt,
                    statusCode,
                    GatewayLogNames.ConfiguredWebClientSource);

                if (IsRetryableProxyStatusCode(statusCode) && attempt < maxAttempts)
                {
                    await DelayProxyRetryAsync(remoteOptions, attempt, cancellationToken);
                    continue;
                }

                return new SourcePackPayload(
                    Ok: false,
                    Bytes: [],
                    ContentType: contentTypes.GetContentType(source.Extension),
                    Error: $"WebClient returned HTTP {statusCode}.");
            }

            var contentLength = response.Content.Headers.ContentLength;
            if (contentLength is > 0 && contentLength.Value > maxFrameBytes)
            {
                return new SourcePackPayload(
                    Ok: false,
                    Bytes: [],
                    ContentType: contentTypes.GetContentType(source.Extension),
                    Error: FormatSourcePackLimitExceededMessage(contentLength.Value, maxFrameBytes));
            }

            await using var contentStream = await response.Content.ReadAsStreamAsync(timeout.Token);
            var bytes = await ReadSourcePackBytesWithLimitAsync(
                contentStream,
                maxFrameBytes,
                contentLength,
                GetSourcePackStreamBufferBytes(options),
                timeout.Token);
            var contentType = response.Content.Headers.ContentType?.MediaType;
            if (string.IsNullOrWhiteSpace(contentType))
            {
                contentType = contentTypes.GetContentType(source.Extension);
            }

            return new SourcePackPayload(
                Ok: bytes.Length > 0,
                Bytes: bytes,
                ContentType: contentType,
                Error: bytes.Length > 0 ? null : "WebClient returned an empty response.");
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            logger.LogWarning(
                "WebClient source pack fetch timed out. Index={FileIndex}, Attempt={Attempt}, Source={SourceEndpoint}",
                source.Index,
                attempt,
                GatewayLogNames.ConfiguredWebClientSource);
        }
        catch (HttpRequestException ex)
        {
            LogWebClientSourcePackFetchFailed(logger, session, source, attempt, ex);
        }
        catch (IOException ex)
        {
            LogWebClientSourcePackFetchFailed(logger, session, source, attempt, ex);
        }
        catch (SourcePackPayloadTooLargeException ex)
        {
            logger.LogWarning(
                ex,
                "Source pack payload exceeded configured limit. Index={FileIndex}, Attempt={Attempt}, Source={SourceEndpoint}",
                source.Index,
                attempt,
                GatewayLogNames.ConfiguredWebClientSource);
            return new SourcePackPayload(
                Ok: false,
                Bytes: [],
                ContentType: contentTypes.GetContentType(source.Extension),
                Error: "Source file is too large for the source-pack transport.");
        }
        catch (InvalidOperationException ex)
        {
            LogWebClientSourcePackFetchFailed(logger, session, source, attempt, ex);
        }

        if (attempt < maxAttempts)
        {
            await DelayProxyRetryAsync(remoteOptions, attempt, cancellationToken);
        }
    }

    return new SourcePackPayload(
        Ok: false,
        Bytes: [],
        ContentType: contentTypes.GetContentType(source.Extension),
        Error: "WebClient source pack fetch exhausted retries.");
}

static void LogWebClientSourcePackFetchFailed(
    ILogger logger,
    GatewaySession session,
    GatewaySourceFile source,
    int attempt,
    Exception ex)
{
    logger.LogWarning(
        ex,
        "WebClient source pack fetch failed. Index={FileIndex}, Attempt={Attempt}, Source={SourceEndpoint}",
        source.Index,
        attempt,
        GatewayLogNames.ConfiguredWebClientSource);
}

static long GetMaxSourcePackFrameBytes(ODVGatewayOptions options)
{
    return Math.Clamp(options.MaxSourcePackFrameBytes, 1L, int.MaxValue);
}

static long GetMaxPrepBodyBytes(ODVGatewayOptions options)
{
    return options.MaxPrepBodyBytes > 0
        ? options.MaxPrepBodyBytes
        : 50L * 1024L * 1024L;
}

static int ClampFormValueLengthLimitBytes(long maxPrepBodyBytes)
{
    // FormOptions.ValueLengthLimit is int-backed, while the gateway runtime option is long so
    // larger transport limits can still be represented by multipart/body-specific settings.
    return (int)Math.Clamp(maxPrepBodyBytes, 1L, int.MaxValue);
}

static long GetMaxSourceProxyBytes(ODVGatewayOptions options)
{
    return options.MaxSourceProxyBytes > 0
        ? Math.Clamp(options.MaxSourceProxyBytes, 1L, int.MaxValue)
        : GetMaxSourcePackFrameBytes(options);
}

static int GetSourcePackStreamBufferBytes(ODVGatewayOptions options)
{
    return Math.Clamp(options.SourcePackStreamBufferBytes, 4096, 1024 * 1024);
}

static async Task<byte[]> ReadSourcePackBytesWithLimitAsync(
    Stream source,
    long maxBytes,
    long? expectedBytes,
    int bufferSize,
    CancellationToken cancellationToken)
{
    if (expectedBytes is > 0 && expectedBytes.Value > maxBytes)
    {
        throw new SourcePackPayloadTooLargeException(
            FormatSourcePackLimitExceededMessage(expectedBytes.Value, maxBytes));
    }

    var initialCapacity = expectedBytes is > 0 and <= int.MaxValue
        ? (int)expectedBytes.Value
        : 0;
    using var output = initialCapacity > 0
        ? new MemoryStream(initialCapacity)
        : new MemoryStream();
    var buffer = new byte[bufferSize];
    var totalBytes = 0L;

    while (true)
    {
        var bytesRead = await source.ReadAsync(buffer.AsMemory(0, buffer.Length), cancellationToken);
        if (bytesRead <= 0)
        {
            if (expectedBytes is long expected && totalBytes != expected)
            {
                throw new EndOfStreamException(
                    "The source stream length changed while it was being read.");
            }

            return output.ToArray();
        }

        totalBytes += bytesRead;
        if (totalBytes > maxBytes)
        {
            throw new SourcePackPayloadTooLargeException(
                FormatSourcePackLimitExceededMessage(totalBytes, maxBytes));
        }

        output.Write(buffer.AsSpan(0, bytesRead));
    }
}

static string FormatSourcePackLimitExceededMessage(long actualBytes, long maxBytes)
{
    return string.Create(
        System.Globalization.CultureInfo.InvariantCulture,
        $"Source file is too large for the source-pack transport. Actual bytes: {actualBytes}. Maximum bytes: {maxBytes}.");
}

static string FormatSourceProxyLimitExceededMessage(long actualBytes, long maxBytes)
{
    return string.Create(
        System.Globalization.CultureInfo.InvariantCulture,
        $"Source file is too large for the gateway source proxy transport. Actual bytes: {actualBytes}. Maximum bytes: {maxBytes}.");
}

static async Task WriteSourcePackFrameAsync(
    HttpResponse response,
    GatewaySourceFile source,
    SourcePackPayload payload,
    CancellationToken cancellationToken)
{
    var payloadBytes = payload.Bytes.LongLength;
    var header = new
    {
        ok = payload.Ok,
        fileIndex = source.Index,
        fileId = source.FileId,
        ext = source.Extension,
        displayName = source.DisplayName,
        contentType = payload.ContentType,
        payloadBytes,
        error = payload.Error
    };
    var headerBytes = JsonSerializer.SerializeToUtf8Bytes(header);
    var headerLength = new byte[4];
    BinaryPrimitives.WriteUInt32LittleEndian(headerLength, checked((uint)headerBytes.Length));

    await response.Body.WriteAsync(headerLength, cancellationToken);
    await response.Body.WriteAsync(headerBytes, cancellationToken);
    if (payload.Bytes.Length > 0)
    {
        await response.Body.WriteAsync(payload.Bytes, cancellationToken);
    }

    await response.Body.FlushAsync(cancellationToken);
}

static async Task<IResult> ProxyWebClientSourceAsync(
    HttpContext httpContext,
    GatewaySession session,
    GatewaySourceFile source,
    string sourceUrl,
    ContentTypeMapper contentTypes,
    ODVGatewayOptions options,
    IHttpClientFactory httpClientFactory,
    WebClientFallbackUrlBuilder fallbackUrlBuilder,
    ILogger logger,
    CancellationToken cancellationToken)
{
    var remoteOptions = options.RemoteInlineSources;
    var maxAttempts = Math.Max(1, remoteOptions.RetryCount + 1);
    var client = httpClientFactory.CreateClient(GatewayHttpClientNames.RemoteInline);
    var maxProxyBytes = GetMaxSourceProxyBytes(options);
    if (!TryParseAbsoluteHttpUri(sourceUrl, out var sourceUri))
    {
        return Results.Json(new
        {
            error = "WebClient source URL was not an absolute HTTP URL.",
            fileIndex = source.Index,
            displayName = source.DisplayName
        }, statusCode: StatusCodes.Status502BadGateway);
    }

    var cookieHeader = BuildWebClientCookieHeader(
        session.Prep.AspxAuth,
        remoteOptions.AspxAuthCookieNames,
        session.Prep.SessionId,
        remoteOptions.SessionCookieNames);

    for (var attempt = 1; attempt <= maxAttempts; attempt += 1)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromMilliseconds(Math.Max(250, remoteOptions.RequestTimeoutMs)));

        try
        {
            var fetch = await SendRemoteSourceFetchAsync(
                client,
                httpContext.Request,
                sourceUri,
                cookieHeader,
                options,
                fallbackUrlBuilder,
                timeout.Token);
            if (fetch.Error is not null)
            {
                logger.LogWarning(
                    "WebClient source proxy redirect was refused. Index={FileIndex}, Attempt={Attempt}, Source={SourceEndpoint}, Reason={Reason}",
                    source.Index,
                    attempt,
                    GatewayLogNames.ConfiguredWebClientSource,
                    fetch.Error);
                return Results.Json(new
                {
                    error = fetch.Error,
                    fileIndex = source.Index,
                    displayName = source.DisplayName
                }, statusCode: StatusCodes.Status502BadGateway);
            }

            using var response = fetch.Response!;
            if (!response.IsSuccessStatusCode)
            {
                var statusCode = (int)response.StatusCode;
                logger.LogWarning(
                    "WebClient source proxy failed. Index={FileIndex}, Attempt={Attempt}, Status={StatusCode}, Source={SourceEndpoint}",
                    source.Index,
                    attempt,
                    statusCode,
                    GatewayLogNames.ConfiguredWebClientSource);

                if (IsRetryableProxyStatusCode(statusCode) && attempt < maxAttempts)
                {
                    await DelayProxyRetryAsync(remoteOptions, attempt, cancellationToken);
                    continue;
                }

                return Results.StatusCode(statusCode);
            }

            var contentLength = response.Content.Headers.ContentLength;
            if (contentLength is > 0 && contentLength.Value > maxProxyBytes)
            {
                logger.LogWarning(
                    "WebClient source proxy response exceeded configured limit. Index={FileIndex}, Attempt={Attempt}, ActualBytes={ActualBytes}, MaxBytes={MaxBytes}, Source={SourceEndpoint}",
                    source.Index,
                    attempt,
                    contentLength.Value,
                    maxProxyBytes,
                    GatewayLogNames.ConfiguredWebClientSource);
                return Results.Json(new
                {
                    error = FormatSourceProxyLimitExceededMessage(contentLength.Value, maxProxyBytes),
                    fileIndex = source.Index,
                    displayName = source.DisplayName
                }, statusCode: StatusCodes.Status502BadGateway);
            }

            // Without Content-Length, validate the whole payload before committing a
            // successful response. Spill to a temporary file above 64 KiB to bound memory;
            // disposal removes it on success, size rejection, timeout, or cancellation.
            await using var bufferedContent = contentLength is null && !HttpMethods.IsHead(httpContext.Request.Method)
                ? new FileBufferingWriteStream(memoryThreshold: 64 * 1024)
                : null;
            if (bufferedContent is not null)
            {
                await using var upstream = await response.Content.ReadAsStreamAsync(timeout.Token);
                await CopyBoundedStreamAsync(upstream, bufferedContent, maxProxyBytes,
                    GetSourcePackStreamBufferBytes(options), timeout.Token);
                contentLength = bufferedContent.Length;
            }

            var cacheControl = options.SourceCacheControl;
            if (!string.IsNullOrWhiteSpace(cacheControl))
            {
                httpContext.Response.Headers.CacheControl = cacheControl;
            }

            httpContext.Response.Headers["X-ODVGateway-Source-Proxy"] = "webclient";
            httpContext.Response.Headers["X-ODVGateway-Source-Index"] =
                source.Index.ToString(System.Globalization.CultureInfo.InvariantCulture);

            var contentType = response.Content.Headers.ContentType?.MediaType;
            if (string.IsNullOrWhiteSpace(contentType))
            {
                contentType = contentTypes.GetContentType(source.Extension);
            }

            httpContext.Response.StatusCode = StatusCodes.Status200OK;
            httpContext.Response.ContentType = contentType;
            if (contentLength is > 0)
            {
                httpContext.Response.ContentLength = contentLength.Value;
            }

            if (HttpMethods.IsHead(httpContext.Request.Method))
            {
                return Results.Empty;
            }

            if (bufferedContent is not null)
            {
                await bufferedContent.DrainBufferAsync(httpContext.Response.Body, timeout.Token);
                return Results.Empty;
            }

            await using var contentStream = await response.Content.ReadAsStreamAsync(timeout.Token);
            await CopyBoundedStreamAsync(
                contentStream,
                httpContext.Response.Body,
                maxProxyBytes,
                GetSourcePackStreamBufferBytes(options),
                timeout.Token);

            return Results.Empty;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            // The downstream client closed the connection. This is not an upstream
            // proxy failure and must not be logged as one.
            httpContext.Abort();
            return Results.Empty;
        }
        catch (Exception ex) when (httpContext.Response.HasStarted &&
            ex is OperationCanceledException or HttpRequestException or IOException or SourcePackPayloadTooLargeException or InvalidOperationException)
        {
            // A started transfer cannot be retried or replaced with a JSON error.
            LogWebClientSourceProxyFailed(logger, session, source, attempt, ex);
            httpContext.Abort();
            return Results.Empty;
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            logger.LogWarning(
                "WebClient source proxy timed out. Index={FileIndex}, Attempt={Attempt}, Source={SourceEndpoint}",
                source.Index,
                attempt,
                GatewayLogNames.ConfiguredWebClientSource);
        }
        catch (HttpRequestException ex)
        {
            LogWebClientSourceProxyFailed(logger, session, source, attempt, ex);
        }
        catch (IOException ex)
        {
            LogWebClientSourceProxyFailed(logger, session, source, attempt, ex);
        }
        catch (SourcePackPayloadTooLargeException ex)
        {
            httpContext.Response.ContentLength = null;
            logger.LogWarning(
                ex,
                "WebClient source proxy response exceeded configured limit. Index={FileIndex}, Attempt={Attempt}, MaxBytes={MaxBytes}, Source={SourceEndpoint}",
                source.Index,
                attempt,
                maxProxyBytes,
                GatewayLogNames.ConfiguredWebClientSource);
            return Results.Json(new
            {
                error = "Source file is too large for the gateway source proxy transport.",
                fileIndex = source.Index,
                displayName = source.DisplayName
            }, statusCode: StatusCodes.Status502BadGateway);
        }
        catch (InvalidOperationException ex)
        {
            LogWebClientSourceProxyFailed(logger, session, source, attempt, ex);
        }

        if (attempt < maxAttempts)
        {
            await DelayProxyRetryAsync(remoteOptions, attempt, cancellationToken);
        }
    }

    return Results.NotFound(new
    {
        error = "WebClient source proxy could not resolve the source file.",
        fileIndex = source.Index,
        displayName = source.DisplayName
    });
}

static async Task<RemoteSourceFetchResult> SendRemoteSourceFetchAsync(
    HttpClient client,
    HttpRequest incomingRequest,
    Uri sourceUri,
    string? cookieHeader,
    ODVGatewayOptions options,
    WebClientFallbackUrlBuilder fallbackUrlBuilder,
    CancellationToken cancellationToken)
{
    const int maxRedirects = 5;

    // The builder already applied this rule to the first URL; repeat it here so
    // every hop, including an unusual direct call, meets the same host rule
    // before the per-session Cookie header is attached.
    if (!fallbackUrlBuilder.IsAllowedForServerFetch(
        incomingRequest,
        sourceUri,
        options.WebClientSourceFallback))
    {
        return new RemoteSourceFetchResult(
            null,
            "WebClient source URL is not allowed by the gateway host rules.");
    }

    var currentUri = sourceUri;
    for (var redirectCount = 0; ; redirectCount += 1)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, currentUri);
        request.Headers.TryAddWithoutValidation("Cache-Control", "no-store");
        request.Headers.TryAddWithoutValidation("Accept", "*/*");
        if (!string.IsNullOrWhiteSpace(cookieHeader))
        {
            request.Headers.TryAddWithoutValidation("Cookie", cookieHeader);
        }

        var response = await client.SendAsync(
            request,
            HttpCompletionOption.ResponseHeadersRead,
            cancellationToken);
        if (!IsRemoteSourceRedirectStatusCode((int)response.StatusCode))
        {
            return new RemoteSourceFetchResult(response, null);
        }

        var location = response.Headers.Location;
        if (location is null)
        {
            return new RemoteSourceFetchResult(response, null);
        }

        if (redirectCount >= maxRedirects)
        {
            response.Dispose();
            return new RemoteSourceFetchResult(null, "WebClient returned too many redirects.");
        }

        Uri? nextUri = location.IsAbsoluteUri ? location : null;
        if (nextUri is null && !Uri.TryCreate(currentUri, location, out nextUri))
        {
            response.Dispose();
            return new RemoteSourceFetchResult(null, "WebClient returned an invalid redirect location.");
        }

        if (currentUri.Scheme == Uri.UriSchemeHttps && nextUri.Scheme == Uri.UriSchemeHttp)
        {
            response.Dispose();
            return new RemoteSourceFetchResult(null, "WebClient redirect from HTTPS to HTTP was refused.");
        }

        if (!fallbackUrlBuilder.IsAllowedForServerFetch(
                incomingRequest,
                nextUri,
                options.WebClientSourceFallback))
        {
            response.Dispose();
            return new RemoteSourceFetchResult(
                null,
                "WebClient redirected to a URL that is not allowed by the gateway host rules.");
        }

        response.Dispose();
        currentUri = nextUri;
    }
}

static bool IsRemoteSourceRedirectStatusCode(int statusCode)
{
    return statusCode is StatusCodes.Status301MovedPermanently
        or StatusCodes.Status302Found
        or StatusCodes.Status303SeeOther
        or StatusCodes.Status307TemporaryRedirect
        or StatusCodes.Status308PermanentRedirect;
}

static bool TryParseAbsoluteHttpUri(string? value, [NotNullWhen(true)] out Uri? uri)
{
    if (Uri.TryCreate(value, UriKind.Absolute, out var parsed) &&
        (parsed.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) ||
         parsed.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
    {
        uri = parsed;
        return true;
    }

    uri = null;
    return false;
}

static async Task CopyBoundedStreamAsync(
    Stream source,
    Stream destination,
    long maxBytes,
    int bufferSize,
    CancellationToken cancellationToken)
{
    var buffer = new byte[bufferSize];
    var totalBytes = 0L;

    while (true)
    {
        var bytesRead = await source.ReadAsync(buffer.AsMemory(0, buffer.Length), cancellationToken);
        if (bytesRead <= 0)
        {
            return;
        }

        totalBytes += bytesRead;
        if (totalBytes > maxBytes)
        {
            throw new SourcePackPayloadTooLargeException(
                FormatSourceProxyLimitExceededMessage(totalBytes, maxBytes));
        }

        await destination.WriteAsync(buffer.AsMemory(0, bytesRead), cancellationToken);
    }
}

static void LogWebClientSourceProxyFailed(
    ILogger logger,
    GatewaySession session,
    GatewaySourceFile source,
    int attempt,
    Exception ex)
{
    logger.LogWarning(
        ex,
        "WebClient source proxy failed. Index={FileIndex}, Attempt={Attempt}, Source={SourceEndpoint}",
        source.Index,
        attempt,
        GatewayLogNames.ConfiguredWebClientSource);
}

static void ValidateTrustedSourceRootConfiguration(
    ODVGatewayOptions options,
    string? contentRootPath = null)
{
    if (!options.TrustClientFilePath)
    {
        return;
    }

    var invalidRoots = DirectSourceFileResolver.GetInvalidTrustedRoots(
        options.TrustedSourceRoots,
        contentRootPath);
    if (invalidRoots.Count == 0)
    {
        var trustedRoots = DirectSourceFileResolver.NormalizeTrustedRoots(
            options.TrustedSourceRoots,
            contentRootPath);
        if (trustedRoots.Count > 0)
        {
            return;
        }

        throw new InvalidOperationException(
            "ODVGateway: TrustedSourceRoots must contain at least one absolute local or UNC path when TrustClientFilePath is enabled.");
    }

    throw new InvalidOperationException(
        "ODVGateway: TrustedSourceRoots must be absolute local or UNC paths when TrustClientFilePath is enabled. " +
        $"Invalid entry count: {invalidRoots.Count}.");
}

static Task DelayProxyRetryAsync(RemoteInlineSourceOptions options, int attempt, CancellationToken cancellationToken)
{
    var delayMs = Math.Max(0, options.RetryBaseDelayMs) * Math.Max(1, attempt);
    return delayMs > 0
        ? Task.Delay(TimeSpan.FromMilliseconds(delayMs), cancellationToken)
        : Task.CompletedTask;
}

static bool IsRetryableProxyStatusCode(int statusCode)
{
    return statusCode == StatusCodes.Status408RequestTimeout ||
        statusCode == StatusCodes.Status429TooManyRequests ||
        statusCode >= 500;
}

static string? BuildWebClientCookieHeader(
    string? aspxAuth,
    IEnumerable<string>? aspxAuthCookieNames,
    string? sessionId,
    IEnumerable<string>? sessionCookieNames)
{
    var parts = BuildCookieParts(aspxAuthCookieNames, aspxAuth)
        .Concat(BuildCookieParts(sessionCookieNames, sessionId))
        .ToArray();

    return parts.Length > 0 ? string.Join("; ", parts) : null;
}

static IEnumerable<string> BuildCookieParts(IEnumerable<string>? cookieNames, string? rawValue)
{
    var value = rawValue?.Trim();
    if (string.IsNullOrWhiteSpace(value)) return [];

    return (cookieNames ?? [])
        .Select(name => name?.Trim())
        .Where(name => !string.IsNullOrWhiteSpace(name))
        .Where(IsValidCookieName)
        .Distinct(StringComparer.OrdinalIgnoreCase)
        .Select(name => $"{name}={Uri.EscapeDataString(value)}");
}

static bool IsValidCookieName(string? name)
{
    if (string.IsNullOrWhiteSpace(name)) return false;

    foreach (var character in name)
    {
        if (character <= 0x20 || character >= 0x7f)
        {
            return false;
        }

        if ("()<>@,;:\\\"/[]?={}".Contains(character, StringComparison.Ordinal))
        {
            return false;
        }
    }

    return true;
}

static bool IsValidCorrelationId(string? value)
{
    if (string.IsNullOrWhiteSpace(value) || value.Length > 128)
    {
        return false;
    }

    foreach (var character in value)
    {
        var isTokenCharacter = char.IsAsciiLetterOrDigit(character)
            || "!#$%&'*+-.^_`|~".Contains(character, StringComparison.Ordinal);
        if (!isTokenCharacter)
        {
            return false;
        }
    }

    return true;
}

static bool TryResolveSessionSource(
    GatewaySessionStore sessions,
    string sessionKey,
    int fileIndex,
    [NotNullWhen(true)] out GatewaySession? session,
    [NotNullWhen(true)] out GatewaySourceFile? source,
    [NotNullWhen(false)] out IResult? error)
{
    session = null;
    source = null;
    if (!sessions.TryGet(sessionKey, out var resolvedSession))
    {
        error = Results.NotFound(new { error = "Gateway session was not found or has expired." });
        return false;
    }

    if (fileIndex < 0 || fileIndex >= resolvedSession.SourceFiles.Count)
    {
        error = Results.NotFound(new { error = "Source file index is outside the prepared session." });
        return false;
    }

    session = resolvedSession;
    source = resolvedSession.SourceFiles[fileIndex];
    error = null!;
    return true;
}

static void LogProductionCompatibilityWarnings(
    ILogger logger,
    ODVGatewayOptions options,
    InitiatorConfigurationStatus initiatorStatus,
    IReadOnlyList<string> hostFilteringAllowedHosts)
{
    if (options.GetUseBundleUrlHandoffWarning() is { } bundleUrlHandoffWarning)
    {
        logger.LogWarning("{BundleUrlHandoffWarning}", bundleUrlHandoffWarning);
    }

    if (WebClientHostIdentityWarnings.Build(options.WebClientSourceFallback, hostFilteringAllowedHosts) is { } hostIdentityWarning)
    {
        logger.LogWarning("{HostIdentityWarning}", hostIdentityWarning);
    }

    if (options.WebClientHandoff.AllowMissingInitiatorHeaders)
    {
        logger.LogWarning(
            "ODVGateway is configured with webClientHandoff.allowMissingInitiatorHeaders enabled. " +
            "This is a development/compatibility setting and should be disabled in production.");
    }

    if (InitiatorConfigurationWarnings.Build(initiatorStatus) is { } initiatorWarning)
    {
        logger.LogWarning("{InitiatorWarning}", initiatorWarning);
    }
}

internal static class InitiatorConfigurationWarnings
{
    /// <summary>
    /// Builds the startup warning for the configured
    /// <c>webClientHandoff.allowedInitiatorUrls</c> list, or null when every
    /// configured entry is valid. Mirrors the rule <see cref="WebClientHandoffGuard"/>
    /// enforces per request: an all-invalid list fails closed and refuses every
    /// handoff, a mixed list ignores the invalid entries, and an intentionally
    /// empty list keeps the legacy fail-open behaviour.
    /// </summary>
    public static string? Build(InitiatorConfigurationStatus status)
    {
        if (status.FailsClosed)
        {
            return "ODVGateway webClientHandoff.allowedInitiatorUrls contains only entries that cannot be " +
                $"parsed ({string.Join(", ", status.InvalidEntries)}). No valid initiator is configured, " +
                "so WebClientHandoffGuard fails closed and every handoff request will be refused.";
        }

        if (status.InvalidEntries.Count > 0)
        {
            return "ODVGateway webClientHandoff.allowedInitiatorUrls contains entries that cannot be parsed " +
                $"and were ignored ({string.Join(", ", status.InvalidEntries)}). " +
                $"{status.ValidCount} valid entries remain.";
        }

        if (status.ValidCount == 0)
        {
            return "ODVGateway is configured with an empty webClientHandoff.allowedInitiatorUrls list. " +
                "This is a development/compatibility setting and should be locked down in production.";
        }

        return null;
    }
}

internal static class WebClientHostIdentityWarnings
{
    /// <summary>
    /// Builds the startup warning for server-side WebClient fetches when no
    /// host names are declared: the fallback is enabled with requireSameHost
    /// and no allowedHosts, while host filtering accepts any host. Fetches
    /// then require the request host to be grounded server-side - it resolves
    /// to this machine or matches the connection's local endpoint - and to
    /// arrive on the port it names, so requests addressed to other hosts are
    /// refused. Null when the deployment already declares its host names
    /// (concrete AllowedHosts or allowedHosts entries) or does not enforce
    /// the same-host rule.
    /// </summary>
    public static string? Build(
        WebClientSourceFallbackOptions fallback,
        IReadOnlyList<string> hostFilteringAllowedHosts)
    {
        if (!fallback.Enabled || !fallback.RequireSameHost)
        {
            return null;
        }

        if (fallback.AllowedHosts.Any(host => !string.IsNullOrWhiteSpace(host)))
        {
            return null;
        }

        if (!string.IsNullOrWhiteSpace(fallback.PublicOrigin))
        {
            return null;
        }

        var identity = WebClientFallbackUrlBuilder.IsHostFilteringUnrestricted(hostFilteringAllowedHosts)
            ? "Only the local IP literal is available without an exact AllowedHosts entry."
            : "Only exact AllowedHosts entries can identify a server by name.";
        return $"WebClient server fetches via known proxies or translated ports will be refused. {identity} " +
            "For these deployments set webClientSourceFallback.publicOrigin to the external HTTP(S) origin.";
    }
}

internal static class GatewayHttpClientNames
{
    public const string RemoteInline = "ODVGateway.RemoteInline";
}

internal static class GatewayLogNames
{
    public const string ConfiguredWebClientSource = "configured-webclient-source";
}

internal sealed record RemoteSourceFetchResult(
    HttpResponseMessage? Response,
    string? Error);

internal sealed class SourcePackPayloadTooLargeException : InvalidOperationException
{
    public SourcePackPayloadTooLargeException(string message)
        : base(message)
    {
    }
}

internal sealed record SourcePackPayload(
    bool Ok,
    byte[] Bytes,
    string ContentType,
    string? Error);
