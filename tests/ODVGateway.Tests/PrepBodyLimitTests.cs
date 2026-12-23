using System.Globalization;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Xml.Linq;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;

namespace ODVGateway.Tests;

// Probes the /prep body limit shared by Kestrel and the in-process IIS host,
// and the error response when a host-level body rejection or an unhandled
// exception reaches the gateway's exception handler.
public sealed class PrepBodyLimitTests
{
    [Fact]
    public void IisServerOptions_FollowTheConfiguredPrepBodyLimit()
    {
        var shippedLimit = ReadShippedMaxPrepBodyBytes();
        using var factory = new PrepLimitFactory();

        var iisOptions = factory.Services.GetRequiredService<IOptions<IISServerOptions>>().Value;

        Assert.Equal(shippedLimit, iisOptions.MaxRequestBodySize);
    }

    [Fact]
    public async Task Prep_WithContentLengthAboveLimit_Returns413()
    {
        using var factory = new PrepLimitFactory(maxPrepBodyBytes: 128);
        using var client = factory.CreateClient();
        var payload = "{\"userId\":\"u1\",\"sessionId\":\"s1\",\"padding\":\""
            + new string('x', 512) + "\"}";
        using var content = new StringContent(payload, Encoding.UTF8, "application/json");

        using var response = await client.PostAsync("/prep", content, TestContext.Current.CancellationToken);
        var body = await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.RequestEntityTooLarge, response.StatusCode);
        Assert.Contains("larger than", body, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task Prep_WhenServerRejectsBodyAsTooLarge_Returns413()
    {
        using var factory = new PrepLimitFactory(configureServices: services =>
            services.AddSingleton<IStartupFilter>(new ThrowingBodyStartupFilter(new BadHttpRequestException(
                "Request body too large.",
                StatusCodes.Status413PayloadTooLarge))));
        using var client = factory.CreateClient();
        using var content = new StringContent(
            "{\"userId\":\"u1\",\"sessionId\":\"s1\"}", Encoding.UTF8, "application/json");

        using var response = await client.PostAsync("/prep", content, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.RequestEntityTooLarge, response.StatusCode);
    }

    [Fact]
    public async Task ExceptionResponse_CarriesCorrelationIdAndSecurityHeaders()
    {
        using var factory = new PrepLimitFactory(configureServices: services =>
            services.AddSingleton<IStartupFilter>(new ThrowingBodyStartupFilter(
                new InvalidOperationException("controlled failure"))));
        using var client = factory.CreateClient();
        using var request = new HttpRequestMessage(HttpMethod.Post, "/prep")
        {
            Content = new StringContent(
                "{\"userId\":\"u1\",\"sessionId\":\"s1\"}", Encoding.UTF8, "application/json")
        };
        request.Headers.TryAddWithoutValidation("X-Correlation-ID", "corr-500-test");

        using var response = await client.SendAsync(request, TestContext.Current.CancellationToken);
        var body = await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.InternalServerError, response.StatusCode);
        Assert.Equal("An unexpected error occurred.", body);
        Assert.Equal("corr-500-test", Assert.Single(response.Headers.GetValues("X-Correlation-ID")));
        Assert.Equal("SAMEORIGIN", Assert.Single(response.Headers.GetValues("X-Frame-Options")));
        Assert.Equal("nosniff", Assert.Single(response.Headers.GetValues("X-Content-Type-Options")));
        Assert.Equal("no-referrer", Assert.Single(response.Headers.GetValues("Referrer-Policy")));
        Assert.Equal("noindex", Assert.Single(response.Headers.GetValues("X-Robots-Tag")));
        Assert.Contains(
            "default-src 'self'",
            Assert.Single(response.Headers.GetValues("Content-Security-Policy")),
            StringComparison.Ordinal);
    }

    [Fact]
    public void WebConfig_MaxAllowedContentLength_MatchesShippedPrepBodyLimit()
    {
        var shippedLimit = ReadShippedMaxPrepBodyBytes();
        var webConfigPath = Path.Join(AppContext.BaseDirectory, "web.config");
        var document = XDocument.Load(webConfigPath);
        var maxAllowedContentLength = document
            .Descendants("requestLimits")
            .Single()
            .Attribute("maxAllowedContentLength")!
            .Value;

        Assert.Equal(
            shippedLimit,
            long.Parse(maxAllowedContentLength, CultureInfo.InvariantCulture));
    }

    private static long ReadShippedMaxPrepBodyBytes()
    {
        using var document = JsonDocument.Parse(
            File.ReadAllText(Path.Join(AppContext.BaseDirectory, "appsettings.json")));
        return document.RootElement
            .GetProperty("ODVGateway")
            .GetProperty("maxPrepBodyBytes")
            .GetInt64();
    }

    private sealed class PrepLimitFactory : WebApplicationFactory<Program>
    {
        private readonly long? _maxPrepBodyBytes;
        private readonly Action<IServiceCollection>? _configureServices;

        public PrepLimitFactory(
            long? maxPrepBodyBytes = null,
            Action<IServiceCollection>? configureServices = null)
        {
            _maxPrepBodyBytes = maxPrepBodyBytes;
            _configureServices = configureServices;
        }

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Test");
            builder.ConfigureAppConfiguration((_, configuration) =>
            {
                var overrides = new Dictionary<string, string?>
                {
                    ["ODVGateway:RequireExplicitOpenDocViewerDistPath"] = "true",
                    ["ODVGateway:OpenDocViewerDistPath"] = ""
                };
                if (_maxPrepBodyBytes is long limit)
                {
                    overrides["ODVGateway:MaxPrepBodyBytes"] = limit.ToString(CultureInfo.InvariantCulture);
                }

                configuration.AddInMemoryCollection(overrides);
            });
            if (_configureServices is not null)
            {
                builder.ConfigureServices(_configureServices);
            }
        }
    }

    private sealed class ThrowingBodyStartupFilter(Exception exception) : IStartupFilter
    {
        public Action<IApplicationBuilder> Configure(Action<IApplicationBuilder> next)
        {
            return app =>
            {
                app.Use(async (context, nextMiddleware) =>
                {
                    context.Request.Body = new ThrowingBodyStream(exception);
                    await nextMiddleware(context);
                });
                next(app);
            };
        }
    }

    private sealed class ThrowingBodyStream(Exception exception) : Stream
    {
        public override bool CanRead => true;

        public override bool CanSeek => false;

        public override bool CanWrite => false;

        public override long Length => throw new NotSupportedException();

        public override long Position
        {
            get => throw new NotSupportedException();
            set => throw new NotSupportedException();
        }

        public override void Flush()
        {
        }

        public override int Read(byte[] buffer, int offset, int count) => throw exception;

        public override ValueTask<int> ReadAsync(
            Memory<byte> buffer,
            CancellationToken cancellationToken = default)
            => ValueTask.FromException<int>(exception);

        public override Task<int> ReadAsync(
            byte[] buffer,
            int offset,
            int count,
            CancellationToken cancellationToken)
            => Task.FromException<int>(exception);

        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

        public override void SetLength(long value) => throw new NotSupportedException();

        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }
}
