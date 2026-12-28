using System.Net;
using Microsoft.AspNetCore.Http;
using ODVGateway.Models;
using ODVGateway.Options;
using ODVGateway.Services;

namespace ODVGateway.Tests;

public sealed class WebClientFallbackUrlBuilderTests
{
    private static WebClientSourceFallbackOptions CreateOptions(
        Action<WebClientSourceFallbackOptions>? configure = null)
    {
        var options = new WebClientSourceFallbackOptions();
        // Ground the "gateway.example" request host in the configured
        // host-filtering list, modelling a deployment that declares its host
        // names. Tests for ungrounded hosts use their own options without it.
        options.SetHostFilteringAllowedHosts(["gateway.example"]);
        configure?.Invoke(options);
        return options;
    }

    private static HttpRequest CreateRequest(string pathBase = "")
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("gateway.example");
        context.Request.PathBase = new PathString(pathBase);
        return context.Request;
    }

    private static GatewaySourceFile CreateFile(
        string filePath = "/direct/missing.tif",
        string? fileId = "file-1",
        string? extension = "tif",
        int index = 3)
    {
        return new GatewaySourceFile
        {
            Index = index,
            DocumentId = "doc-1",
            DocumentIndex = 0,
            FileNumber = 1,
            FileId = fileId,
            Extension = extension,
            FilePath = filePath,
            DisplayName = "display.tif"
        };
    }

    private static WebClientFallbackUrlResult Build(
        GatewaySourceFile file,
        WebClientSourceFallbackOptions options,
        HttpRequest? request = null,
        string sessionKey = "session-key")
    {
        return new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(request ?? CreateRequest(), sessionKey, file, options);
    }

    [Fact]
    public void Build_Disabled_ReturnsNone()
    {
        var result = Build(CreateFile(), CreateOptions(o => o.Enabled = false));

        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_UseWhenDirectFileMissingFalse_ReturnsNone()
    {
        var result = Build(CreateFile(), CreateOptions(o => o.UseWhenDirectFileMissing = false));

        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_FilePathIsAbsoluteHttpUrlOnRequestHost_ReturnsFilePathUrl()
    {
        var file = CreateFile(filePath: "https://gateway.example/streams/file-1");
        var result = Build(file, CreateOptions(o => o.UrlTemplate = "/ignored/{fileId}"));

        Assert.Equal(WebClientFallbackUrlKind.FilePath, result.Kind);
        Assert.Equal("https://gateway.example/streams/file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathAbsoluteUrlOtherHost_RequireSameHost_FallsThroughToTemplate()
    {
        var file = CreateFile(filePath: "https://other.example/streams/file-1");
        var result = Build(file, CreateOptions());

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal("https://gateway.example/WebClientODV/DocumentView/GetStream/?ticket=file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathAbsoluteUrlOtherHost_InAllowedHosts_ReturnsFilePathUrl()
    {
        var file = CreateFile(filePath: "https://webclient.example:8443/streams/file-1");
        var options = CreateOptions(o => o.AllowedHosts = ["https://webclient.example:8443"]);

        var result = Build(file, options);

        Assert.Equal(WebClientFallbackUrlKind.FilePath, result.Kind);
        Assert.Equal("https://webclient.example:8443/streams/file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathAbsoluteUrlOtherHost_BareHostPortAllowedHost_Matches()
    {
        // A bare "host:port" AllowedHosts entry (no scheme) must match. On
        // .NET, Uri.TryCreate("host:port", Absolute) succeeds with the host
        // text as scheme and an empty Host, so HostMatches must only treat
        // the entry as a URI when the scheme is http/https and otherwise use
        // the port-split parse.
        var file = CreateFile(filePath: "https://webclient.example:8443/streams/file-1");
        var options = CreateOptions(o => o.AllowedHosts = ["webclient.example:8443"]);

        var result = Build(file, options);

        Assert.Equal(WebClientFallbackUrlKind.FilePath, result.Kind);
        Assert.Equal("https://webclient.example:8443/streams/file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathAbsoluteUrlOtherHost_BareIpv4HostPortAllowedHost_Matches()
    {
        var file = CreateFile(filePath: "http://10.20.30.40:8080/streams/file-1");
        var options = CreateOptions(o => o.AllowedHosts = ["10.20.30.40:8080"]);

        var result = Build(file, options);

        Assert.Equal(WebClientFallbackUrlKind.FilePath, result.Kind);
        Assert.Equal("http://10.20.30.40:8080/streams/file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathAbsoluteUrlOtherHost_AllowedHostWithWrongPort_FallsThroughToTemplate()
    {
        var file = CreateFile(filePath: "https://webclient.example:8443/streams/file-1");
        var options = CreateOptions(o => o.AllowedHosts = ["webclient.example:9443"]);

        var result = Build(file, options);

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
    }

    [Fact]
    public void Build_FilePathIsUncShare_FallsThroughToTemplate()
    {
        var file = CreateFile(filePath: @"\\fileserver\share\doc.tif");
        var result = Build(file, CreateOptions());

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal("https://gateway.example/WebClientODV/DocumentView/GetStream/?ticket=file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathIsLocalDrivePath_FallsThroughToTemplate()
    {
        var file = CreateFile(filePath: @"E:\Shares\doc.tif");
        var result = Build(file, CreateOptions());

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
    }

    [Fact]
    public void Build_FilePathRootRelative_ReturnsRequestHostUrl()
    {
        var file = CreateFile(filePath: "/webclient/stream/file-1");
        var result = Build(file, CreateOptions());

        Assert.Equal(WebClientFallbackUrlKind.FilePath, result.Kind);
        Assert.Equal("https://gateway.example/webclient/stream/file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathRelative_ReturnsRequestHostUrlWithSlash()
    {
        var file = CreateFile(filePath: "webclient/stream/file-1");
        var result = Build(file, CreateOptions());

        Assert.Equal(WebClientFallbackUrlKind.FilePath, result.Kind);
        Assert.Equal("https://gateway.example/webclient/stream/file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathSchemeRelative_UsesTheRequestSchemeOnTheRequestHost()
    {
        // A scheme-relative ("//host/path") reference carries the request
        // scheme. It must be checked before Uri.TryCreate: on .NET
        // "//host/path" parses as an absolute file:// URI, which would take
        // the absolute branch and be rejected as a non-http(s) URL before a
        // later scheme-relative branch is reached.
        var file = CreateFile(filePath: "//gateway.example/streams/file-1");
        var result = Build(file, CreateOptions());

        Assert.Equal(WebClientFallbackUrlKind.FilePath, result.Kind);
        Assert.Equal("https://gateway.example/streams/file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathSchemeRelativeOtherHost_RequireSameHost_FallsThroughToTemplate()
    {
        var file = CreateFile(filePath: "//other.example/streams/file-1");
        var result = Build(file, CreateOptions());

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal("https://gateway.example/WebClientODV/DocumentView/GetStream/?ticket=file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathSchemeRelativeOtherHost_InAllowedHosts_ReturnsFilePathUrl()
    {
        var file = CreateFile(filePath: "//webclient.example/streams/file-1");
        var options = CreateOptions(o => o.AllowedHosts = ["https://webclient.example"]);

        var result = Build(file, options);

        Assert.Equal(WebClientFallbackUrlKind.FilePath, result.Kind);
        Assert.Equal("https://webclient.example/streams/file-1", result.Url);
    }

    [Fact]
    public void Build_FilePathDisabled_SkipsFilePathAndUsesTemplate()
    {
        var file = CreateFile(filePath: "https://gateway.example/streams/file-1");
        var options = CreateOptions(o => o.UseFilePathUrlWhenDirectFileMissing = false);

        var result = Build(file, options);

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
    }

    [Fact]
    public void Build_TemplatePlaceholders_AreReplacedAndEscaped()
    {
        var file = CreateFile(fileId: "id/with space", extension: "tif", index: 7);
        var options = CreateOptions(o =>
        {
            o.UseFilePathUrlWhenDirectFileMissing = false;
            o.UrlTemplate = "/view/{fileId}/{sessionKey}/{fileIndex}/{extension}";
        });

        var result = Build(file, options, sessionKey: "key+1");

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal(
            "https://gateway.example/view/id%2Fwith%20space/key%2B1/7/tif",
            result.Url);
    }

    [Fact]
    public void Build_TemplateWithoutLeadingSlash_UsesPathBase()
    {
        var options = CreateOptions(o =>
        {
            o.UseFilePathUrlWhenDirectFileMissing = false;
            o.UrlTemplate = "view/{fileId}";
        });

        var result = Build(CreateFile(), options, request: CreateRequest(pathBase: "/gateway"));

        Assert.Equal("https://gateway.example/gateway/view/file-1", result.Url);
    }

    [Fact]
    public void Build_AbsoluteTemplateOnOtherHost_RequireSameHost_ReturnsNone()
    {
        var options = CreateOptions(o =>
        {
            o.UseFilePathUrlWhenDirectFileMissing = false;
            o.UrlTemplate = "https://other.example/view/{fileId}";
        });

        var result = Build(CreateFile(), options);

        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_AbsoluteTemplateOnOtherHost_InAllowedHosts_ReturnsTemplateUrl()
    {
        var options = CreateOptions(o =>
        {
            o.UseFilePathUrlWhenDirectFileMissing = false;
            o.UrlTemplate = "https://webclient.example/view/{fileId}";
            o.AllowedHosts = ["https://webclient.example"];
        });

        var result = Build(CreateFile(), options);

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal("https://webclient.example/view/file-1", result.Url);
    }

    [Fact]
    public void Build_RelativeFallback_RequestHostNamesAnotherServer_ReturnsNone()
    {
        // The gateway's own endpoint is 10.9.8.7, but the request Host names
        // another server. With requireSameHost and no allowedHosts, neither
        // the relative file path nor the relative default template may become
        // a server-side fetch target.
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("other-server:8080");
        context.Connection.LocalIpAddress = IPAddress.Parse("10.9.8.7");

        var options = new WebClientSourceFallbackOptions();
        var resolver = new FakeHostResolver(
            new Dictionary<string, IPAddress[]>(), []);
        var result = new WebClientFallbackUrlBuilder(resolver)
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);

        Assert.Same(WebClientFallbackUrlResult.None, result);
        Assert.Empty(resolver.ResolveCalls);
    }

    [Fact]
    public void Build_RelativeTemplate_GroundedByConnectionLocalEndpoint_ReturnsRequestHostUrl()
    {
        // No host-filtering list (open filtering): the IP-literal request
        // host matches the connection's local endpoint, so the relative
        // default template resolves exactly as before.
        var context = new DefaultHttpContext();
        context.Request.Scheme = "http";
        context.Request.Host = new HostString("10.20.30.40:8080");
        context.Connection.LocalIpAddress = IPAddress.Parse("10.20.30.40");
        context.Connection.LocalPort = 8080;

        var options = new WebClientSourceFallbackOptions
        {
            UseFilePathUrlWhenDirectFileMissing = false
        };
        var result = new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal(
            "http://10.20.30.40:8080/WebClientODV/DocumentView/GetStream/?ticket=file-1",
            result.Url);
    }

    [Fact]
    public void Build_RelativeTemplate_GroundedByHostFiltering_ReturnsRequestHostUrl()
    {
        // The CreateOptions helper grounds "gateway.example" in the
        // host-filtering list: the same-host deployment keeps resolving its
        // relative default template unchanged.
        var options = CreateOptions(o => o.UseFilePathUrlWhenDirectFileMissing = false);

        var result = Build(CreateFile(), options);

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal(
            "https://gateway.example/WebClientODV/DocumentView/GetStream/?ticket=file-1",
            result.Url);
    }

    [Fact]
    public void Build_RequireSameHostFalse_AbsoluteOtherHost_ReturnsUrl()
    {
        var options = CreateOptions(o =>
        {
            o.UseFilePathUrlWhenDirectFileMissing = false;
            o.UrlTemplate = "https://other.example/view/{fileId}";
            o.RequireSameHost = false;
        });

        var result = Build(CreateFile(), options);

        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal("https://other.example/view/file-1", result.Url);
    }

    [Fact]
    public void Build_BareAllowedHost_AllowsOtherPort()
    {
        // Operator-listed hosts stay trusted for any port: allowedHosts
        // entries keep the historical port leniency, unlike the
        // request-derived same-host branch.
        var file = CreateFile(filePath: "https://webclient.example:8443/streams/file-1");
        var options = CreateOptions(o => o.AllowedHosts = ["webclient.example"]);

        var result = Build(file, options);

        Assert.Equal(WebClientFallbackUrlKind.FilePath, result.Kind);
        Assert.Equal("https://webclient.example:8443/streams/file-1", result.Url);
    }

    [Fact]
    public void Build_AbsoluteTemplate_SameHostOtherPort_ReturnsNone()
    {
        // The Host header carries no port, so its effective port is the scheme
        // default (443). An absolute fallback URL to the same host on another
        // port must be refused even though the host itself is the gateway's
        // own endpoint (10.20.30.40).
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("10.20.30.40");
        context.Connection.LocalIpAddress = IPAddress.Parse("10.20.30.40");

        var options = new WebClientSourceFallbackOptions
        {
            UseFilePathUrlWhenDirectFileMissing = false,
            UrlTemplate = "https://10.20.30.40:8443/view/{fileId}"
        };
        var result = new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);

        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Theory]
    [InlineData("https://gateway.example", "gateway.example", true)]
    [InlineData("https://gateway.example:8443", "gateway.example:8443", true)]
    [InlineData("https://gateway.example", "gateway.example:8443", false)]
    [InlineData("http://gateway.example:443", "gateway.example", false)]
    [InlineData("https://gateway.example", "other.example", false)]
    [InlineData("https://gateway.example/path", "gateway.example", false)]
    public void PublicOrigin_AcrossPortMapping(string origin, string host, bool expected)
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString(host);
        context.Connection.LocalPort = 5000;
        var options = new WebClientSourceFallbackOptions { UseFilePathUrlWhenDirectFileMissing = false };
        using var config = new Microsoft.Extensions.Configuration.ConfigurationManager();
        config["PublicOrigin"] = origin;
        Microsoft.Extensions.Configuration.ConfigurationBinder.Bind(config, options);
        var builder = new WebClientFallbackUrlBuilder();
        var result = builder.BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Equal(expected, result.Kind == WebClientFallbackUrlKind.Template);
        Assert.Equal(expected, builder.IsAllowedForServerFetch(context.Request, new Uri($"https://{host}/next"), options));
    }

    [Fact]
    public void Build_RelativeTemplate_LocalDnsAnswerRequiresDeclaration()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "http";
        context.Request.Host = new HostString("odv.example.org");
        context.Connection.LocalIpAddress = IPAddress.Parse("10.0.0.30");
        context.Connection.LocalPort = 80;
        var options = new WebClientSourceFallbackOptions { UseFilePathUrlWhenDirectFileMissing = false };
        var builder = new WebClientFallbackUrlBuilder(new FakeHostResolver(
            new Dictionary<string, IPAddress[]> { ["odv.example.org"] = [IPAddress.Parse("10.0.0.30")] },
            [IPAddress.Parse("10.0.0.30")]));
        var result = builder.BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_RelativeTemplate_DnsHostResolvingElsewhere_ReturnsNone_F1()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "http";
        context.Request.Host = new HostString("odv.example.org");
        context.Connection.LocalIpAddress = IPAddress.Parse("10.0.0.30");
        context.Connection.LocalPort = 80;
        var options = new WebClientSourceFallbackOptions { UseFilePathUrlWhenDirectFileMissing = false };
        var builder = new WebClientFallbackUrlBuilder(new FakeHostResolver(
            new Dictionary<string, IPAddress[]> { ["odv.example.org"] = [IPAddress.Parse("10.9.9.9")] },
            [IPAddress.Parse("10.0.0.30")]));
        var result = builder.BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_RelativeTemplate_InterfaceDnsAnswerRequiresDeclaration()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "http";
        context.Request.Host = new HostString("odv.example.org");
        context.Connection.LocalIpAddress = IPAddress.Parse("10.0.0.30");
        context.Connection.LocalPort = 80;
        var options = new WebClientSourceFallbackOptions { UseFilePathUrlWhenDirectFileMissing = false };
        var builder = new WebClientFallbackUrlBuilder(new FakeHostResolver(
            new Dictionary<string, IPAddress[]> { ["odv.example.org"] = [IPAddress.Parse("10.0.0.31"), IPAddress.Parse("192.0.2.1")] },
            [IPAddress.Parse("10.0.0.31")]));
        var result = builder.BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_HostHeaderPortEqualsArrivalPort_ReturnsUrl_F2()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("gateway.example:443");
        context.Connection.LocalPort = 443;
        var options = CreateOptions(o => o.UseFilePathUrlWhenDirectFileMissing = false);
        var result = new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal("https://gateway.example:443/WebClientODV/DocumentView/GetStream/?ticket=file-1", result.Url);
    }

    [Fact]
    public void Build_ForwardedProxyEnabled_FromKnownProxy_RequiresDeclaredOrigin()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("gateway.example:8443");
        context.Connection.LocalPort = 5000;
        context.Connection.RemoteIpAddress = IPAddress.Parse("10.0.0.5");
        var options = CreateOptions(o => o.UseFilePathUrlWhenDirectFileMissing = false);
        options.SetForwardedProxy(true, ["10.0.0.5"]);
        var result = new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_ForwardedProxyEnabled_DirectClient_AppliesArrivalPortCheck()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("gateway.example:8443");
        context.Connection.LocalPort = 5000;
        context.Connection.RemoteIpAddress = IPAddress.Parse("10.0.0.9");
        var options = CreateOptions(o => o.UseFilePathUrlWhenDirectFileMissing = false);
        options.SetForwardedProxy(true, ["10.0.0.5"]);
        var result = new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_ForwardedProxy_OriginalRemoteIsKnownProxy_RequiresDeclaredOrigin()
    {
        // Forwarded-header processing replaced RemoteIpAddress with the
        // forwarded client address; the captured original remote address is
        // the known proxy, so the Host was proxy-supplied.
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("gateway.example:8443");
        context.Connection.LocalPort = 5000;
        context.Connection.RemoteIpAddress = IPAddress.Parse("10.0.0.9");
        context.Items[WebClientFallbackUrlBuilder.OriginalRemoteIpAddressItemKey] =
            IPAddress.Parse("10.0.0.5");
        var options = CreateOptions(o => o.UseFilePathUrlWhenDirectFileMissing = false);
        options.SetForwardedProxy(true, ["10.0.0.5"]);
        var result = new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void BuildBrowser_RelativeTemplate_UngroundedHost_ReturnsUrl()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("other-server:8080");
        context.Connection.LocalIpAddress = IPAddress.Parse("10.9.8.7");
        var options = new WebClientSourceFallbackOptions { UseFilePathUrlWhenDirectFileMissing = false };
        var result = new WebClientFallbackUrlBuilder()
            .BuildBrowserFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Equal(WebClientFallbackUrlKind.Template, result.Kind);
        Assert.Equal("https://other-server:8080/WebClientODV/DocumentView/GetStream/?ticket=file-1", result.Url);
    }

    private sealed class FakeHostResolver(
        IReadOnlyDictionary<string, IPAddress[]> resolved,
        IPAddress[] localAddresses) : IWebClientHostAddressResolver
    {
        public List<string> ResolveCalls { get; } = [];

        public IPAddress[] ResolveHost(string host)
        {
            ResolveCalls.Add(host);
            return resolved.TryGetValue(host, out var addresses) ? addresses : [];
        }

        public IPAddress[] GetLocalAddresses() => localAddresses;
    }

    [Fact]
    public void Build_HostHeaderPortDiffersFromArrivalPort_ReturnsNone_F2()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("gateway.example:8080");
        context.Connection.LocalIpAddress = IPAddress.Parse("10.20.30.40");
        context.Connection.LocalPort = 443;
        var options = CreateOptions(o => o.UseFilePathUrlWhenDirectFileMissing = false);
        var result = new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_WildcardHostFiltering_RequiresDeclaration()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("odv.example.org");
        var options = new WebClientSourceFallbackOptions { UseFilePathUrlWhenDirectFileMissing = false };
        options.SetHostFilteringAllowedHosts(["*.example.org"]);
        var result = new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Theory]
    [InlineData("example.org.evil")]
    [InlineData("evilexample.org")]
    [InlineData("example.org")]
    public void Build_WildcardHostFiltering_DoesNotGroundNonSubdomain_F3(string host)
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString(host);
        var options = new WebClientSourceFallbackOptions { UseFilePathUrlWhenDirectFileMissing = false };
        options.SetHostFilteringAllowedHosts(["*.example.org"]);
        var result = new WebClientFallbackUrlBuilder()
            .BuildFallbackUrl(context.Request, "session-key", CreateFile(), options);
        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_MissingFileId_ReturnsNone()
    {
        var options = CreateOptions(o => o.UseFilePathUrlWhenDirectFileMissing = false);

        var result = Build(CreateFile(fileId: null), options);

        Assert.Same(WebClientFallbackUrlResult.None, result);
    }

    [Fact]
    public void Build_EmptyUrlTemplate_ReturnsNone()
    {
        var options = CreateOptions(o =>
        {
            o.UseFilePathUrlWhenDirectFileMissing = false;
            o.UrlTemplate = "  ";
        });

        var result = Build(CreateFile(), options);

        Assert.Same(WebClientFallbackUrlResult.None, result);
    }
}
