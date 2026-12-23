using System.Text.Json.Nodes;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging;

namespace ODVGateway.Tests;

/// <summary>
/// The initiator allowlist is classified into valid and invalid entries by
/// <c>WebClientHandoffGuard.GetInitiatorConfigurationStatus</c>. Both consumer
/// surfaces must report the effective configuration: <c>/health</c> counts only
/// the valid entries, and the startup warning names invalid entries (and says
/// that every handoff is refused when the list fails closed).
/// </summary>
public sealed class InitiatorStatusStartupTests
{
    [Fact]
    public async Task Health_AllAllowedInitiatorsInvalid_ReportsZeroValidInitiators()
    {
        var distPath = CreateDistDirectory();
        try
        {
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: ["*.example.se", "exa mple.se"]);
            using var client = factory.CreateClient();

            var payload = await GetHealthAsync(client);

            Assert.Equal(
                0,
                payload["webClientHandoff"]!["allowedInitiatorCount"]!.GetValue<int>());
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    [Fact]
    public async Task Health_MixedAllowedInitiators_ReportsOnlyValidEntryCount()
    {
        var distPath = CreateDistDirectory();
        try
        {
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: ["https://webclient.example", "*.example.se", "/app"]);
            using var client = factory.CreateClient();

            var payload = await GetHealthAsync(client);

            Assert.Equal(
                2,
                payload["webClientHandoff"]!["allowedInitiatorCount"]!.GetValue<int>());
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    [Fact]
    public async Task Health_WildcardSchemeInitiator_ReportsZeroValidOneInvalidAndFailsClosed()
    {
        var distPath = CreateDistDirectory();
        try
        {
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: ["https://*.example.se"]);
            using var client = factory.CreateClient();

            var payload = await GetHealthAsync(client);

            Assert.Equal(
                0,
                payload["webClientHandoff"]!["allowedInitiatorCount"]!.GetValue<int>());
            Assert.Equal(
                1,
                payload["webClientHandoff"]!["invalidInitiatorCount"]!.GetValue<int>());
            Assert.True(
                payload["webClientHandoff"]!["initiatorListFailsClosed"]!.GetValue<bool>());
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    [Fact]
    public async Task Health_SingleSlashSchemeInitiator_ReportsZeroValidOneInvalidAndFailsClosed()
    {
        var distPath = CreateDistDirectory();
        try
        {
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: ["https:/x.se"]);
            using var client = factory.CreateClient();

            var payload = await GetHealthAsync(client);

            Assert.Equal(
                0,
                payload["webClientHandoff"]!["allowedInitiatorCount"]!.GetValue<int>());
            Assert.Equal(
                1,
                payload["webClientHandoff"]!["invalidInitiatorCount"]!.GetValue<int>());
            Assert.True(
                payload["webClientHandoff"]!["initiatorListFailsClosed"]!.GetValue<bool>());
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    [Fact]
    public async Task Health_MixedValidAndWildcardSchemeInitiator_ReportsOneValidOneInvalid()
    {
        var distPath = CreateDistDirectory();
        try
        {
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: ["https://webclient.example", "https://*.example.se"]);
            using var client = factory.CreateClient();

            var payload = await GetHealthAsync(client);

            Assert.Equal(
                1,
                payload["webClientHandoff"]!["allowedInitiatorCount"]!.GetValue<int>());
            Assert.Equal(
                1,
                payload["webClientHandoff"]!["invalidInitiatorCount"]!.GetValue<int>());
            Assert.False(
                payload["webClientHandoff"]!["initiatorListFailsClosed"]!.GetValue<bool>());
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    [Fact]
    public void Startup_WildcardSchemeInitiator_LogsOnlyInvalidEntriesWarningAndRefusal()
    {
        var distPath = CreateDistDirectory();
        try
        {
            var logs = new CaptureLoggerProvider();
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: ["https://*.example.se"],
                loggerProvider: logs);
            using var client = factory.CreateClient();

            var warning = Assert.Single(logs.Warnings, entry =>
                entry.Contains("allowedInitiatorUrls", StringComparison.Ordinal));
            Assert.Contains("https://*.example.se", warning);
            Assert.Contains("only entries that cannot be parsed", warning);
            Assert.Contains("refused", warning, StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    [Fact]
    public void Startup_MixedValidAndWildcardSchemeInitiator_LogsWarningNamingInvalidEntry()
    {
        var distPath = CreateDistDirectory();
        try
        {
            var logs = new CaptureLoggerProvider();
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: ["https://webclient.example", "https://*.example.se"],
                loggerProvider: logs);
            using var client = factory.CreateClient();

            var warning = Assert.Single(logs.Warnings, entry =>
                entry.Contains("allowedInitiatorUrls", StringComparison.Ordinal));
            Assert.Contains("https://*.example.se", warning);
            Assert.Contains("1 valid", warning);
            Assert.DoesNotContain("https://webclient.example", warning);
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    [Fact]
    public void Startup_AllAllowedInitiatorsInvalid_LogsWarningNamingInvalidEntriesAndRefusal()
    {
        var distPath = CreateDistDirectory();
        try
        {
            var logs = new CaptureLoggerProvider();
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: ["*.example.se", "exa mple.se"],
                loggerProvider: logs);
            using var client = factory.CreateClient();

            var warning = Assert.Single(logs.Warnings, entry =>
                entry.Contains("allowedInitiatorUrls", StringComparison.Ordinal));
            Assert.Contains("*.example.se", warning);
            Assert.Contains("exa mple.se", warning);
            Assert.Contains("refused", warning, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain("empty webClientHandoff.allowedInitiatorUrls", warning);
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    [Fact]
    public void Startup_MixedAllowedInitiators_LogsWarningNamingInvalidEntries()
    {
        var distPath = CreateDistDirectory();
        try
        {
            var logs = new CaptureLoggerProvider();
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: ["https://webclient.example", "*.example.se"],
                loggerProvider: logs);
            using var client = factory.CreateClient();

            var warning = Assert.Single(logs.Warnings, entry =>
                entry.Contains("allowedInitiatorUrls", StringComparison.Ordinal));
            Assert.Contains("*.example.se", warning);
            Assert.Contains("1 valid", warning);
            Assert.DoesNotContain("https://webclient.example", warning);
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    [Fact]
    public void Startup_IntentionallyEmptyAllowedInitiators_KeepsEmptyListWarning()
    {
        var distPath = CreateDistDirectory();
        try
        {
            var logs = new CaptureLoggerProvider();
            using var factory = new InitiatorFactory(
                distPath,
                allowedInitiatorUrls: [],
                loggerProvider: logs);
            using var client = factory.CreateClient();

            var warning = Assert.Single(logs.Warnings, entry =>
                entry.Contains("allowedInitiatorUrls", StringComparison.Ordinal));
            Assert.Contains("empty webClientHandoff.allowedInitiatorUrls", warning);
        }
        finally
        {
            DeleteTempDirectory(distPath);
        }
    }

    private static async Task<JsonObject> GetHealthAsync(HttpClient client)
    {
        using var response = await client.GetAsync("/health", TestContext.Current.CancellationToken);
        var payload = JsonNode.Parse(
            await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken))!.AsObject();
        Assert.NotNull(payload);
        return payload;
    }

    private static string CreateDistDirectory()
    {
        var path = Path.Join(Path.GetTempPath(), "odvgateway-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(path);
        File.WriteAllText(Path.Join(path, "index.html"), "<!doctype html><html></html>");
        return path;
    }

    private static void DeleteTempDirectory(string path)
    {
        if (Directory.Exists(path))
        {
            Directory.Delete(path, recursive: true);
        }
    }

    private sealed class InitiatorFactory : WebApplicationFactory<Program>
    {
        private readonly string _distPath;
        private readonly string[] _allowedInitiatorUrls;
        private readonly ILoggerProvider? _loggerProvider;

        public InitiatorFactory(
            string distPath,
            string[] allowedInitiatorUrls,
            ILoggerProvider? loggerProvider = null)
        {
            _distPath = distPath;
            _allowedInitiatorUrls = allowedInitiatorUrls;
            _loggerProvider = loggerProvider;
        }

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Test");

            if (_loggerProvider is not null)
            {
                builder.ConfigureLogging(logging => logging.AddProvider(_loggerProvider));
            }

            builder.ConfigureAppConfiguration((_, configuration) =>
            {
                var overrides = new Dictionary<string, string?>
                {
                    ["ODVGateway:OpenDocViewerDistPath"] = _distPath,
                    ["ODVGateway:RequireExplicitOpenDocViewerDistPath"] = "true"
                };
                for (var index = 0; index < _allowedInitiatorUrls.Length; index++)
                {
                    overrides[$"ODVGateway:WebClientHandoff:AllowedInitiatorUrls:{index}"] =
                        _allowedInitiatorUrls[index];
                }

                configuration.AddInMemoryCollection(overrides);
            });
        }
    }

    private sealed class CaptureLoggerProvider : ILoggerProvider
    {
        private readonly List<(LogLevel Level, string Message)> _entries = [];

        public IReadOnlyList<string> Warnings
        {
            get
            {
                lock (_entries)
                {
                    return _entries
                        .Where(entry => entry.Level == LogLevel.Warning)
                        .Select(entry => entry.Message)
                        .ToArray();
                }
            }
        }

        public ILogger CreateLogger(string categoryName)
        {
            return new CaptureLogger(this);
        }

        public void Dispose()
        {
        }

        private void Add(LogLevel level, string message)
        {
            lock (_entries)
            {
                _entries.Add((level, message));
            }
        }

        private sealed class CaptureLogger(CaptureLoggerProvider owner) : ILogger
        {
            public IDisposable? BeginScope<TState>(TState state)
                where TState : notnull
            {
                return null;
            }

            public bool IsEnabled(LogLevel logLevel)
            {
                return true;
            }

            public void Log<TState>(
                LogLevel logLevel,
                EventId eventId,
                TState state,
                Exception? exception,
                Func<TState, Exception?, string> formatter)
            {
                owner.Add(logLevel, formatter(state, exception));
            }
        }
    }
}
