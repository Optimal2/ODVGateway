using System.Net;
using System.Net.Sockets;
using System.Text;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using ODVGateway.Models;
using ODVGateway.Services;

namespace ODVGateway.Tests;

// Probes the real "ODVGateway.RemoteInline" HttpClient registration through a
// loopback upstream: the shared handler must not keep upstream cookies between
// sessions, and redirects must be validated hop by hop before the per-session
// Cookie header is sent.
public sealed class RemoteInlineHttpClientTests
{
    [Fact]
    public async Task UpstreamSetCookie_IsNotReplayedToAnotherSession()
    {
        var upstream = new LoopbackUpstream(_ => new UpstreamResponse(
            StatusCode: 200,
            Reason: "OK",
            Body: Encoding.ASCII.GetBytes("ABC"),
            ContentType: "image/png",
            SetCookie: "upstream_leak=from-session-a; Path=/"));
        await using var _ = upstream;
        using var factory = new RemoteProxyFactory($"http://127.0.0.1:{upstream.Port}/stream/{{fileId}}");
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("http://gateway.test")
        });
        var sessionA = StoreSession(factory, "user-a", "sid-a", "auth-a");
        var sessionB = StoreSession(factory, "user-b", "sid-b", "auth-b");

        using var first = await client.GetAsync(
            $"/source/{Uri.EscapeDataString(sessionA.SessionKey)}/0",
            TestContext.Current.CancellationToken);
        Assert.Equal(HttpStatusCode.OK, first.StatusCode);

        using var second = await client.GetAsync(
            $"/source/{Uri.EscapeDataString(sessionB.SessionKey)}/0",
            TestContext.Current.CancellationToken);
        Assert.Equal(HttpStatusCode.OK, second.StatusCode);

        var requests = upstream.Requests;
        Assert.Equal(2, requests.Count);
        Assert.Contains("auth-a", requests[0].Cookie ?? string.Empty);
        Assert.Contains("auth-b", requests[1].Cookie ?? string.Empty);
        Assert.DoesNotContain("upstream_leak", requests[1].Cookie ?? string.Empty);
    }

    [Fact]
    public async Task CrossHostRedirect_IsRefusedWithoutSendingCookie()
    {
        var target = new LoopbackUpstream(_ => new UpstreamResponse(
            StatusCode: 200,
            Reason: "OK",
            Body: Encoding.ASCII.GetBytes("STOLEN"),
            ContentType: "text/plain"));
        await using var __ = target;
        var origin = new LoopbackUpstream(_ => new UpstreamResponse(
            StatusCode: 302,
            Reason: "Found",
            Location: $"http://localhost:{target.Port}/stolen"));
        await using var ___ = origin;
        using var factory = new RemoteProxyFactory($"http://127.0.0.1:{origin.Port}/stream/{{fileId}}");
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("http://gateway.test")
        });
        var session = StoreSession(factory, "user-a", "sid-a", "auth-secret");

        using var response = await client.GetAsync(
            $"/source/{Uri.EscapeDataString(session.SessionKey)}/0",
            TestContext.Current.CancellationToken);
        var body = await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken);

        Assert.Empty(target.Requests);
        Assert.Equal(HttpStatusCode.BadGateway, response.StatusCode);
        Assert.DoesNotContain("STOLEN", body);
    }

    [Fact]
    public async Task SameHostRedirect_IsFollowedWithTheSessionCookie()
    {
        LoopbackUpstream? origin = null;
        origin = new LoopbackUpstream(request =>
            request.Target.StartsWith("/stream/", StringComparison.Ordinal)
                ? new UpstreamResponse(
                    StatusCode: 302,
                    Reason: "Found",
                    Location: $"http://127.0.0.1:{origin!.Port}/final.png")
                : new UpstreamResponse(
                    StatusCode: 200,
                    Reason: "OK",
                    Body: Encoding.ASCII.GetBytes("FINAL"),
                    ContentType: "image/png"));
        await using var _ = origin;
        using var factory = new RemoteProxyFactory($"http://127.0.0.1:{origin.Port}/stream/{{fileId}}");
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("http://gateway.test")
        });
        var session = StoreSession(factory, "user-a", "sid-a", "auth-secret");

        using var response = await client.GetAsync(
            $"/source/{Uri.EscapeDataString(session.SessionKey)}/0",
            TestContext.Current.CancellationToken);
        var body = await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal("FINAL", body);
        var requests = origin.Requests;
        Assert.Equal(2, requests.Count);
        Assert.Equal("/stream/file-1", requests[0].Target);
        Assert.Equal("/final.png", requests[1].Target);
        Assert.Contains("auth-secret", requests[0].Cookie ?? string.Empty);
        Assert.Contains("auth-secret", requests[1].Cookie ?? string.Empty);
    }

    [Theory]
    [InlineData("https", "http://source.test/end", false, null)]
    [InlineData("https", "https://source.test/end", true, null)]
    [InlineData("http", "http://source.test/end", true, null)]
    [InlineData("http", "https://source.test/end", true, null)]
    [InlineData("https", "https://source.test/next", false, "http://source.test/end")]
    [InlineData("http", "https://source.test/next", false, "http://source.test/end")]
    [InlineData("https", "end", true, null)]
    public async Task SourceRedirectSequence(
        string scheme, string location, bool allowed, string? secondLocation)
    {
        var handler = new SequenceHandler(location, secondLocation);
        using var factory = new RemoteProxyFactory($"{scheme}://source.test/stream/{{fileId}}");
        using var app = factory.WithWebHostBuilder(builder =>
        {
            builder.ConfigureAppConfiguration((_, config) => config.AddInMemoryCollection(
                new Dictionary<string, string?>
                {
                    ["ODVGateway:WebClientSourceFallback:AllowedHosts:0"] = "https://source.test",
                    ["ODVGateway:WebClientSourceFallback:AllowedHosts:1"] = "http://source.test"
                }));
            builder.ConfigureServices(services => services.AddHttpClient("ODVGateway.RemoteInline")
                .ConfigurePrimaryHttpMessageHandler(() => handler));
        });
        using var client = app.CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri("http://gateway.test")
        });
        var session = StoreSession(app, "user-a", "sid-a", "auth-test");
        using var response = await client.GetAsync(
            $"/source/{Uri.EscapeDataString(session.SessionKey)}/0",
            TestContext.Current.CancellationToken);

        var start = new Uri($"{scheme}://source.test/stream/file-1");
        var expected = new List<Uri> { start };
        if (allowed || secondLocation is not null)
        {
            expected.Add(new Uri(start, location));
        }

        Assert.Equal(expected, handler.Requests);
        Assert.Equal(allowed ? HttpStatusCode.OK : HttpStatusCode.BadGateway, response.StatusCode);
    }

    private sealed class SequenceHandler(string first, string? second) : HttpMessageHandler
    {
        public List<Uri> Requests { get; } = [];

        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Requests.Add(request.RequestUri!);
            Assert.Contains("auth-test", Assert.Single(request.Headers.GetValues("Cookie")));
            var location = Requests.Count switch { 1 => first, 2 => second, _ => null };
            return Task.FromResult(location is null
                ? new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent([1, 2, 3]) }
                : new HttpResponseMessage(HttpStatusCode.Redirect)
                {
                    Headers = { Location = new Uri(location, UriKind.RelativeOrAbsolute) }
                });
        }
    }

    private static GatewaySession StoreSession(
        WebApplicationFactory<Program> factory,
        string userId,
        string sessionId,
        string aspxAuth)
    {
        return factory.Services.GetRequiredService<GatewaySessionStore>().Store(new WebClientPrepRequest
        {
            UserId = userId,
            SessionId = sessionId,
            AspxAuth = aspxAuth,
            PortableDocuments =
            [
                new WebClientPortableDocument
                {
                    DocumentId = "document-1",
                    FileData = ["file-1|png|"]
                }
            ]
        }).Session!;
    }

    private sealed class RemoteProxyFactory(string urlTemplate) : WebApplicationFactory<Program>
    {
        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Test");
            builder.ConfigureAppConfiguration((_, configuration) => configuration.AddInMemoryCollection(
                new Dictionary<string, string?>
                {
                    ["AllowedHosts"] = "gateway.test",
                    ["ODVGateway:RequireExplicitOpenDocViewerDistPath"] = "true",
                    ["ODVGateway:OpenDocViewerDistPath"] = "",
                    ["ODVGateway:TrustClientFilePath"] = "false",
                    ["ODVGateway:WebClientSourceFallback:UrlTemplate"] = urlTemplate,
                    ["ODVGateway:WebClientSourceFallback:UseFilePathUrlWhenDirectFileMissing"] = "false",
                    ["ODVGateway:WebClientSourceFallback:AllowedHosts:0"] = "127.0.0.1",
                    ["ODVGateway:WebClientSourceFallback:RequireSameHost"] = "true",
                    ["ODVGateway:WebClientSourceFallback:ProxyThroughGatewayAboveSourceCount"] = "0",
                    ["ODVGateway:RemoteInlineSources:RetryCount"] = "0",
                    ["ODVGateway:RemoteInlineSources:RequestTimeoutMs"] = "5000"
                }));
        }
    }

    private sealed record ReceivedUpstreamRequest(string Method, string Target, string? Cookie);

    private sealed record UpstreamResponse(
        int StatusCode,
        string Reason,
        byte[]? Body = null,
        string? ContentType = null,
        string? Location = null,
        string? SetCookie = null);

    private sealed class LoopbackUpstream : IAsyncDisposable
    {
        private readonly TcpListener _listener;
        private readonly CancellationTokenSource _stop = new();
        private readonly List<ReceivedUpstreamRequest> _requests = [];
        private readonly Task _acceptTask;
        private readonly Func<ReceivedUpstreamRequest, UpstreamResponse> _responder;

        public LoopbackUpstream(Func<ReceivedUpstreamRequest, UpstreamResponse> responder)
        {
            _responder = responder;
            _listener = new TcpListener(IPAddress.Loopback, 0);
            _listener.Start();
            Port = ((IPEndPoint)_listener.LocalEndpoint).Port;
            _acceptTask = Task.Run(AcceptLoopAsync);
        }

        public int Port { get; }

        public IReadOnlyList<ReceivedUpstreamRequest> Requests
        {
            get
            {
                lock (_requests)
                {
                    return _requests.ToArray();
                }
            }
        }

        private async Task AcceptLoopAsync()
        {
            while (!_stop.IsCancellationRequested)
            {
                TcpClient client;
                try
                {
                    client = await _listener.AcceptTcpClientAsync(_stop.Token);
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch (SocketException)
                {
                    break;
                }

                _ = Task.Run(() => HandleConnectionAsync(client));
            }
        }

        private async Task HandleConnectionAsync(TcpClient client)
        {
            using (client)
            {
                try
                {
                    var stream = client.GetStream();
                    var headerBytes = new List<byte>();
                    var buffer = new byte[4096];
                    while (true)
                    {
                        var read = await stream.ReadAsync(buffer, _stop.Token);
                        if (read <= 0)
                        {
                            return;
                        }

                        headerBytes.AddRange(buffer.AsSpan(0, read).ToArray());
                        if (ContainsHeaderTerminator(headerBytes) || headerBytes.Count > 64 * 1024)
                        {
                            break;
                        }
                    }

                    var text = Encoding.ASCII.GetString(headerBytes.ToArray());
                    var headerEnd = text.IndexOf("\r\n\r\n", StringComparison.Ordinal);
                    var lines = text[..headerEnd].Split("\r\n");
                    var requestLine = lines[0].Split(' ');
                    var headers = new Dictionary<string, List<string>>(StringComparer.OrdinalIgnoreCase);
                    foreach (var line in lines.Skip(1))
                    {
                        var colon = line.IndexOf(':');
                        if (colon <= 0)
                        {
                            continue;
                        }

                        var name = line[..colon].Trim();
                        var value = line[(colon + 1)..].Trim();
                        if (!headers.TryGetValue(name, out var values))
                        {
                            values = [];
                            headers[name] = values;
                        }

                        values.Add(value);
                    }

                    var received = new ReceivedUpstreamRequest(
                        requestLine[0],
                        requestLine.Length > 1 ? requestLine[1] : "/",
                        headers.TryGetValue("Cookie", out var cookies) ? string.Join("; ", cookies) : null);
                    lock (_requests)
                    {
                        _requests.Add(received);
                    }

                    var response = _responder(received);
                    var responseBytes = BuildResponseBytes(response);
                    await stream.WriteAsync(responseBytes, _stop.Token);
                    await stream.FlushAsync(_stop.Token);
                }
                catch (OperationCanceledException)
                {
                }
                catch (IOException)
                {
                }
                catch (ObjectDisposedException)
                {
                }
            }
        }

        private static byte[] BuildResponseBytes(UpstreamResponse response)
        {
            var body = response.Body ?? [];
            var headers = new StringBuilder();
            headers.Append($"HTTP/1.1 {response.StatusCode} {response.Reason}\r\n");
            if (response.Location is not null)
            {
                headers.Append($"Location: {response.Location}\r\n");
            }

            if (response.SetCookie is not null)
            {
                headers.Append($"Set-Cookie: {response.SetCookie}\r\n");
            }

            if (response.ContentType is not null)
            {
                headers.Append($"Content-Type: {response.ContentType}\r\n");
            }

            headers.Append($"Content-Length: {body.Length}\r\n");
            headers.Append("Connection: close\r\n\r\n");
            var headerBytes = Encoding.ASCII.GetBytes(headers.ToString());
            var combined = new byte[headerBytes.Length + body.Length];
            headerBytes.CopyTo(combined, 0);
            body.CopyTo(combined, headerBytes.Length);
            return combined;
        }

        private static bool ContainsHeaderTerminator(List<byte> bytes)
        {
            if (bytes.Count < 4)
            {
                return false;
            }

            var count = bytes.Count;
            return bytes[count - 4] == (byte)'\r'
                && bytes[count - 3] == (byte)'\n'
                && bytes[count - 2] == (byte)'\r'
                && bytes[count - 1] == (byte)'\n';
        }

        public async ValueTask DisposeAsync()
        {
            await _stop.CancelAsync();
            _listener.Stop();
            try
            {
                await _acceptTask;
            }
            catch (OperationCanceledException)
            {
            }

            _stop.Dispose();
        }
    }
}
