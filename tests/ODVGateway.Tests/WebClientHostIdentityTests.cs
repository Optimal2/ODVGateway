using System.Net;
using System.Text.Json.Nodes;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using ODVGateway.Models;
using ODVGateway.Options;
using ODVGateway.Services;

namespace ODVGateway.Tests;

// The request Host header is caller-controlled. Server-side WebClient fetches
// must not treat it as the gateway's own identity on its own: the host rule
// additionally requires the request host to be grounded in server-side state
// (the configured host-filtering list, or the connection's local endpoint).
public sealed class WebClientHostIdentityTests
{
    [Fact]
    public async Task Source_ForgedHostHeader_ProxyRefusesWithoutFetching()
    {
        using var factory = new OpenFilterProxyFactory();
        using var client = factory.CreateClient();
        client.DefaultRequestHeaders.Host = "127.0.0.2:8080";
        var session = factory.Services.GetRequiredService<GatewaySessionStore>().Store(new WebClientPrepRequest
        {
            UserId = "test-user",
            SessionId = "test-session",
            PortableDocuments = [new WebClientPortableDocument
            {
                DocumentId = "document-1",
                FileData = ["file-1|pdf|"]
            }]
        }).Session!;

        using var response = await client.GetAsync(
            $"/source/{Uri.EscapeDataString(session.SessionKey)}/0",
            TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Forbidden, response.StatusCode);
        Assert.Equal(0, factory.Handler.RequestCount);
    }

    [Theory]
    [InlineData(null, new string[0])]
    [InlineData("", new string[0])]
    [InlineData("  ", new string[0])]
    [InlineData("example.com", new[] { "example.com" })]
    [InlineData("example.com;localhost", new[] { "example.com", "localhost" })]
    [InlineData(" example.com ; ;localhost ", new[] { "example.com", "localhost" })]
    [InlineData("*", new[] { "*" })]
    public void ParseHostFilteringAllowedHosts_SplitsOnSemicolonsAndTrims(
        string? configuredValue,
        string[] expected)
    {
        Assert.Equal(
            expected,
            WebClientFallbackUrlBuilder.ParseHostFilteringAllowedHosts(configuredValue));
    }

    [Theory]
    [InlineData(null, true)]
    [InlineData("", true)]
    [InlineData("*", true)]
    [InlineData(" * ; ", true)]
    [InlineData("example.com", false)]
    [InlineData("*,example.com", false)]
    [InlineData("*;example.com", true)]
    [InlineData("example.com; * ", true)]
    public void IsHostFilteringUnrestricted_RecognizesCatchAllEntries(
        string? configuredValue,
        bool expected)
    {
        var snapshot = WebClientFallbackUrlBuilder.ParseHostFilteringAllowedHosts(configuredValue);

        Assert.Equal(expected, WebClientFallbackUrlBuilder.IsHostFilteringUnrestricted(snapshot));
    }

    [Fact]
    public void HostIdentityWarning_OpenFilteringWithFallbackEnabled_NamesBothSettings()
    {
        var fallback = new WebClientSourceFallbackOptions();

        var warning = WebClientHostIdentityWarnings.Build(fallback, []);

        Assert.NotNull(warning);
        Assert.Contains("webClientSourceFallback", warning, StringComparison.Ordinal);
        Assert.Contains("AllowedHosts", warning, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public void HostIdentityWarning_FallbackNotEnforcing_ReturnsNull(
        bool enabled,
        bool requireSameHost)
    {
        var fallback = new WebClientSourceFallbackOptions
        {
            Enabled = enabled,
            RequireSameHost = requireSameHost
        };

        Assert.Null(WebClientHostIdentityWarnings.Build(fallback, []));
    }

    [Fact]
    public void HostIdentityWarning_AllowedHostConfigured_ReturnsNull()
    {
        var fallback = new WebClientSourceFallbackOptions
        {
            AllowedHosts = ["webclient.example"]
        };

        Assert.Null(WebClientHostIdentityWarnings.Build(fallback, []));
    }

    [Fact]
    public void HostIdentityWarning_ConcreteHostFiltering_ExplainsTranslatedPorts()
    {
        var fallback = new WebClientSourceFallbackOptions();

        Assert.Contains("publicOrigin",
            WebClientHostIdentityWarnings.Build(
                fallback,
                WebClientFallbackUrlBuilder.ParseHostFilteringAllowedHosts("example.com")));
    }

    [Fact]
    public async Task Health_OpenHostFiltering_ReportsUnrestricted()
    {
        using var factory = new OpenFilterProxyFactory();
        using var client = factory.CreateClient();

        var payload = await GetHealthAsync(client);

        Assert.True(
            payload["webClientSourceFallback"]!["hostFilteringUnrestricted"]!.GetValue<bool>());
    }

    [Fact]
    public async Task Health_ConcreteHostFiltering_ReportsRestricted()
    {
        using var factory = new ConcreteFilterProxyFactory();
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("http://gateway.test")
        });

        var payload = await GetHealthAsync(client);

        Assert.False(
            payload["webClientSourceFallback"]!["hostFilteringUnrestricted"]!.GetValue<bool>());
    }

    [Fact]
    public async Task Source_LocalDnsAnswer_RequiresDeclaration()
    {
        using var factory = new DnsGroundedProxyFactory();
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("http://odv.example.org")
        });
        var session = StoreSession(factory);

        using var response = await client.GetAsync(
            $"/source/{Uri.EscapeDataString(session.SessionKey)}/0",
            TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Forbidden, response.StatusCode);
        Assert.Equal(0, factory.Handler.RequestCount);
    }

    [Fact]
    public async Task Source_DnsHostResolvingElsewhere_ProxyRefusesWithoutFetching()
    {
        using var factory = new DnsGroundedProxyFactory();
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("http://other.example.org")
        });
        var session = StoreSession(factory);

        using var response = await client.GetAsync(
            $"/source/{Uri.EscapeDataString(session.SessionKey)}/0",
            TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Forbidden, response.StatusCode);
        Assert.Equal(0, factory.Handler.RequestCount);
    }

    [Fact]
    public async Task Source_ForwardedOrigin_ChecksRedirectPort()
    {
        using var factory = new DnsGroundedProxyFactory();
        using var app = factory.WithWebHostBuilder(builder => builder
            .UseSetting("ODVGateway:ForwardedProxy:Enabled", "true")
            .UseSetting("ODVGateway:ForwardedProxy:KnownProxies:0", "192.0.2.10")
            .UseSetting("ODVGateway:WebClientSourceFallback:PublicOrigin", "https://gateway.example:8443"));
        using var client = app.CreateClient();
        client.DefaultRequestHeaders.Add("X-Forwarded-Host", "gateway.example:8443");
        client.DefaultRequestHeaders.Add("X-Forwarded-Proto", "https");
        client.DefaultRequestHeaders.Add("X-Forwarded-For", "192.0.2.11");
        factory.Handler.Redirect = new Uri("https://gateway.example:9443/next");
        var session = StoreSession(app);
        using var response = await client.GetAsync(
            $"/source/{Uri.EscapeDataString(session.SessionKey)}/0",
            TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.BadGateway, response.StatusCode);
        Assert.Equal(1, factory.Handler.RequestCount);
        Assert.Equal("https://gateway.example:8443", factory.Handler.Origin);
    }

    private static GatewaySession StoreSession(WebApplicationFactory<Program> factory)
    {
        return factory.Services.GetRequiredService<GatewaySessionStore>().Store(new WebClientPrepRequest
        {
            UserId = "test-user",
            SessionId = "test-session",
            PortableDocuments = [new WebClientPortableDocument
            {
                DocumentId = "document-1",
                FileData = ["file-1|pdf|"]
            }]
        }).Session!;
    }

    private static async Task<JsonObject> GetHealthAsync(HttpClient client)
    {
        using var response = await client.GetAsync("/health", TestContext.Current.CancellationToken);
        return JsonNode.Parse(
            await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken))!.AsObject();
    }

    private sealed class ConcreteFilterProxyFactory : WebApplicationFactory<Program>
    {
        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Test");
            builder.ConfigureAppConfiguration((_, configuration) => configuration.AddInMemoryCollection(
                new Dictionary<string, string?>
                {
                    ["AllowedHosts"] = "gateway.test",
                    ["ODVGateway:RequireExplicitOpenDocViewerDistPath"] = "true",
                    ["ODVGateway:OpenDocViewerDistPath"] = ""
                }));
        }
    }

    private sealed class OpenFilterProxyFactory : WebApplicationFactory<Program>
    {
        public StubHandler Handler { get; } = new();

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Test");
            builder.ConfigureAppConfiguration((_, configuration) => configuration.AddInMemoryCollection(
                new Dictionary<string, string?>
                {
                    ["AllowedHosts"] = "*",
                    ["ODVGateway:RequireExplicitOpenDocViewerDistPath"] = "true",
                    ["ODVGateway:OpenDocViewerDistPath"] = "",
                    ["ODVGateway:WebClientSourceFallback:ProxyThroughGatewayAboveSourceCount"] = "0"
                }));
            builder.ConfigureServices(services => services.AddHttpClient("ODVGateway.RemoteInline")
                .ConfigurePrimaryHttpMessageHandler(() => Handler));
        }
    }

    private sealed class DnsGroundedProxyFactory : WebApplicationFactory<Program>
    {
        public StubHandler Handler { get; } = new();

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Test");
            builder.ConfigureAppConfiguration((_, configuration) => configuration.AddInMemoryCollection(
                new Dictionary<string, string?>
                {
                    ["AllowedHosts"] = "*",
                    ["ODVGateway:RequireExplicitOpenDocViewerDistPath"] = "true",
                    ["ODVGateway:OpenDocViewerDistPath"] = "",
                    ["ODVGateway:WebClientSourceFallback:ProxyThroughGatewayAboveSourceCount"] = "0"
                }));
            builder.ConfigureServices(services => services.AddHttpClient("ODVGateway.RemoteInline")
                .ConfigurePrimaryHttpMessageHandler(() => Handler));
            builder.ConfigureTestServices(services =>
            {
                services.AddSingleton<IWebClientHostAddressResolver>(new FakeHostResolver());
                services.AddSingleton<IStartupFilter>(new ConnectionStampStartupFilter());
            });
        }
    }

    private sealed class FakeHostResolver : IWebClientHostAddressResolver
    {
        public IPAddress[] ResolveHost(string host) => host switch
        {
            "odv.example.org" => [IPAddress.Parse("10.0.0.30")],
            _ => [IPAddress.Parse("10.9.9.9")]
        };

        public IPAddress[] GetLocalAddresses() => [IPAddress.Parse("10.0.0.30")];
    }

    private sealed class ConnectionStampStartupFilter : IStartupFilter
    {
        public Action<IApplicationBuilder> Configure(Action<IApplicationBuilder> next) => app =>
        {
            app.Use(async (context, nextMiddleware) =>
            {
                context.Connection.LocalIpAddress = IPAddress.Parse("10.0.0.30");
                context.Connection.RemoteIpAddress = IPAddress.Parse("192.0.2.10");
                context.Connection.LocalPort = 80;
                await nextMiddleware();
            });
            next(app);
        };
    }

    private sealed class StubHandler : HttpMessageHandler
    {
        public Uri? Redirect { get; set; }
        public string? Origin { get; private set; }
        public int RequestCount { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            RequestCount++;
            Origin = request.RequestUri?.GetLeftPart(UriPartial.Authority);
            if (Redirect is not null)
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.Redirect)
                {
                    Headers = { Location = Redirect }
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent([1, 2, 3, 4])
            });
        }
    }
}
