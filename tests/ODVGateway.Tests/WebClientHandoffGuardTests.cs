using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;
using ODVGateway.Options;
using ODVGateway.Services;

namespace ODVGateway.Tests;

public sealed class WebClientHandoffGuardTests
{
    private const string AllowedInitiator = "https://webclient.example";

    private static WebClientHandoffGuard CreateGuard(
        string[]? allowedInitiatorUrls = null,
        bool allowMissingInitiatorHeaders = false,
        ILogger<WebClientHandoffGuard>? logger = null)
    {
        var options = new ODVGatewayOptions
        {
            WebClientHandoff = new WebClientHandoffOptions
            {
                AllowedInitiatorUrls = allowedInitiatorUrls ?? [AllowedInitiator],
                AllowMissingInitiatorHeaders = allowMissingInitiatorHeaders
            }
        };

        return new WebClientHandoffGuard(
            new StaticOptionsMonitor<ODVGatewayOptions>(options),
            logger ?? new ListLogger<WebClientHandoffGuard>());
    }

    private static HttpRequest CreateRequest()
    {
        var context = new DefaultHttpContext();
        context.Request.Scheme = "https";
        context.Request.Host = new HostString("gateway.example");
        return context.Request;
    }

    [Fact]
    public void Validate_EmptyAllowedInitiatorUrls_AllowsRequest()
    {
        var guard = CreateGuard(allowedInitiatorUrls: []);
        var request = CreateRequest();

        var result = guard.Validate(request);

        Assert.True(result.IsAllowed);
        Assert.Equal(0, guard.RejectedCount);
    }

    [Theory]
    [InlineData("*.example.se")]
    [InlineData("*")]
    [InlineData("exa mple.se")]
    public void Validate_AllAllowedInitiatorUrlsInvalid_RejectsAndIncrementsRejectedCount(string invalidEntry)
    {
        var guard = CreateGuard(allowedInitiatorUrls: [invalidEntry]);
        var request = CreateRequest();
        request.Headers.Referer = "https://anything.example/app";

        var result = guard.Validate(request);

        Assert.False(result.IsAllowed);
        Assert.NotNull(result.Reason);
        Assert.Equal(1, guard.RejectedCount);
    }

    [Fact]
    public void Validate_AllAllowedInitiatorUrlsInvalid_RejectsEvenWhenMissingInitiatorHeadersAllowed()
    {
        var guard = CreateGuard(
            allowedInitiatorUrls: ["*.example.se"],
            allowMissingInitiatorHeaders: true);
        var request = CreateRequest();

        var result = guard.Validate(request);

        Assert.False(result.IsAllowed);
        Assert.Equal(1, guard.RejectedCount);
    }

    [Fact]
    public void Validate_MatchingReferer_AllowsRequest()
    {
        var guard = CreateGuard();
        var request = CreateRequest();
        request.Headers.Referer = $"{AllowedInitiator}/app/documents";

        var result = guard.Validate(request);

        Assert.True(result.IsAllowed);
        Assert.NotNull(result.Initiator);
    }

    [Fact]
    public void Validate_MatchingOrigin_AllowsRequest()
    {
        var guard = CreateGuard();
        var request = CreateRequest();
        request.Headers.Origin = AllowedInitiator;

        var result = guard.Validate(request);

        Assert.True(result.IsAllowed);
        Assert.NotNull(result.Initiator);
    }

    [Fact]
    public void Validate_NonMatchingInitiator_RejectsAndIncrementsRejectedCount()
    {
        var guard = CreateGuard();
        var request = CreateRequest();
        request.Headers.Referer = "https://evil.example/phishing";

        var result = guard.Validate(request);

        Assert.False(result.IsAllowed);
        Assert.NotNull(result.Reason);
        Assert.Equal(1, guard.RejectedCount);

        guard.Validate(request);
        Assert.Equal(2, guard.RejectedCount);
    }

    [Fact]
    public void Validate_NonMatchingInitiator_RejectionCarriesTheAttemptedInitiator()
    {
        var guard = CreateGuard();
        var request = CreateRequest();
        request.Headers.Referer = "https://evil.example/phishing";

        var result = guard.Validate(request);

        Assert.False(result.IsAllowed);
        Assert.Equal("https://evil.example/phishing", result.Initiator);
    }

    [Fact]
    public void Validate_MissingInitiatorHeaders_RejectionHasNoInitiator()
    {
        var guard = CreateGuard(allowMissingInitiatorHeaders: false);
        var request = CreateRequest();

        var result = guard.Validate(request);

        Assert.False(result.IsAllowed);
        Assert.Null(result.Initiator);
    }

    [Fact]
    public void Validate_MissingInitiatorHeaders_AllowsWhenConfigured()
    {
        var guard = CreateGuard(allowMissingInitiatorHeaders: true);
        var request = CreateRequest();

        var result = guard.Validate(request);

        Assert.True(result.IsAllowed);
        Assert.Equal(0, guard.RejectedCount);
    }

    [Fact]
    public void Validate_MissingInitiatorHeaders_RejectsWhenNotConfigured()
    {
        var guard = CreateGuard(allowMissingInitiatorHeaders: false);
        var request = CreateRequest();

        var result = guard.Validate(request);

        Assert.False(result.IsAllowed);
        Assert.NotNull(result.Reason);
        Assert.Equal(1, guard.RejectedCount);
    }

    [Fact]
    public void Validate_MixedValidAndInvalidAllowedInitiatorUrls_UsesValidEntriesAndLogsInvalidEntry()
    {
        var logger = new ListLogger<WebClientHandoffGuard>();
        var guard = CreateGuard(
            allowedInitiatorUrls: [AllowedInitiator, "*.example.se"],
            logger: logger);

        var allowedRequest = CreateRequest();
        allowedRequest.Headers.Referer = $"{AllowedInitiator}/app";
        Assert.True(guard.Validate(allowedRequest).IsAllowed);

        var rejectedRequest = CreateRequest();
        rejectedRequest.Headers.Referer = "https://evil.example/app";
        Assert.False(guard.Validate(rejectedRequest).IsAllowed);

        var warning = Assert.Single(logger.Warnings);
        Assert.Contains("*.example.se", warning);
        Assert.Contains("1 valid entries remain", warning);
    }

    [Theory]
    [InlineData("https://*.example.se")]
    [InlineData("ftp://webclient.example")]
    [InlineData("https://")]
    public void Validate_SchemeSeparatorEntryThatIsNotAnHttpAbsoluteUri_IsInvalidAndFailsClosed(string invalidEntry)
    {
        var logger = new ListLogger<WebClientHandoffGuard>();
        var guard = CreateGuard(allowedInitiatorUrls: [invalidEntry], logger: logger);
        var status = guard.GetInitiatorConfigurationStatus();

        Assert.Equal(0, status.ValidCount);
        Assert.Equal([invalidEntry], status.InvalidEntries);
        Assert.True(status.FailsClosed);

        var request = CreateRequest();
        request.Headers.Referer = "https://anything.example/app";
        var result = guard.Validate(request);

        Assert.False(result.IsAllowed);
        Assert.Equal(1, guard.RejectedCount);

        var warning = Assert.Single(logger.Warnings);
        Assert.Contains(invalidEntry, warning);
        Assert.Contains("only entries that cannot be parsed", warning);
    }

    [Theory]
    [InlineData("https:/x.se")]
    [InlineData("HTTPS:/X.SE")]
    [InlineData("http:/x.se")]
    [InlineData("ftp:/x.se")]
    [InlineData("FILE:/x.se")]
    [InlineData("mailto:/x.se")]
    [InlineData("foo:/x.se")]
    [InlineData("https:443")]
    [InlineData("HTTPS:8443")]
    [InlineData("http:80")]
    [InlineData("http:80/x")]
    public void Validate_SingleSlashSchemeEntry_IsInvalidAndFailsClosed(string invalidEntry)
    {
        var logger = new ListLogger<WebClientHandoffGuard>();
        var guard = CreateGuard(allowedInitiatorUrls: [invalidEntry], logger: logger);
        var status = guard.GetInitiatorConfigurationStatus();

        Assert.Equal(0, status.ValidCount);
        Assert.Equal([invalidEntry], status.InvalidEntries);
        Assert.True(status.FailsClosed);

        var request = CreateRequest();
        request.Headers.Referer = "https://anything.example/app";
        var result = guard.Validate(request);

        Assert.False(result.IsAllowed);
        Assert.Equal(1, guard.RejectedCount);

        var warning = Assert.Single(logger.Warnings);
        Assert.Contains(invalidEntry, warning);
        Assert.Contains("only entries that cannot be parsed", warning);
    }

    [Fact]
    public void Validate_MixedValidAndWildcardSchemeEntry_KeepsValidEntryAndLogsWildcardAsInvalid()
    {
        const string wildcardEntry = "https://*.example.se";
        var logger = new ListLogger<WebClientHandoffGuard>();
        var guard = CreateGuard(
            allowedInitiatorUrls: [AllowedInitiator, wildcardEntry],
            logger: logger);

        var status = guard.GetInitiatorConfigurationStatus();
        Assert.Equal(1, status.ValidCount);
        Assert.Equal([wildcardEntry], status.InvalidEntries);
        Assert.False(status.FailsClosed);

        var allowedRequest = CreateRequest();
        allowedRequest.Headers.Referer = $"{AllowedInitiator}/app";
        Assert.True(guard.Validate(allowedRequest).IsAllowed);

        var rejectedRequest = CreateRequest();
        rejectedRequest.Headers.Referer = "https://evil.example/app";
        Assert.False(guard.Validate(rejectedRequest).IsAllowed);

        var warning = Assert.Single(logger.Warnings);
        Assert.Contains(wildcardEntry, warning);
        Assert.DoesNotContain(AllowedInitiator, warning);
        Assert.Contains("1 valid entries remain", warning);
    }

    [Fact]
    public void Validate_IntentionallyEmptyAllowedInitiatorUrls_AllowsWithoutLogging()
    {
        string[][] configurations = [[], [""], ["   ", "\t"]];

        foreach (var configuration in configurations)
        {
            var logger = new ListLogger<WebClientHandoffGuard>();
            var guard = CreateGuard(allowedInitiatorUrls: configuration, logger: logger);
            var request = CreateRequest();
            request.Headers.Referer = "https://anything.example/app";

            var result = guard.Validate(request);

            Assert.True(result.IsAllowed);
            Assert.Equal(0, guard.RejectedCount);
            Assert.Empty(logger.Warnings);
        }
    }

    [Fact]
    public void Validate_InvalidEntries_LogsOncePerDistinctConfigurationValue()
    {
        var logger = new ListLogger<WebClientHandoffGuard>();
        var options = new ODVGatewayOptions
        {
            WebClientHandoff = new WebClientHandoffOptions
            {
                AllowedInitiatorUrls = ["*.example.se"]
            }
        };
        var monitor = new MutableOptionsMonitor<ODVGatewayOptions>(options);
        var guard = new WebClientHandoffGuard(monitor, logger);
        var request = CreateRequest();

        guard.Validate(request);
        guard.Validate(request);
        Assert.Single(logger.Warnings);

        options.WebClientHandoff.AllowedInitiatorUrls = ["*"];
        guard.Validate(request);
        guard.Validate(request);
        Assert.Equal(2, logger.Warnings.Count);
        Assert.Contains("*", logger.Warnings[1]);

        // A clean configuration clears the marker, so returning to the first
        // invalid value logs it again.
        options.WebClientHandoff.AllowedInitiatorUrls = [AllowedInitiator];
        guard.Validate(request);
        Assert.Equal(2, logger.Warnings.Count);

        options.WebClientHandoff.AllowedInitiatorUrls = ["*.example.se"];
        guard.Validate(request);
        Assert.Equal(3, logger.Warnings.Count);
    }

    [Fact]
    public void GetInitiatorConfigurationStatus_AllEntriesInvalid_ReportsFailsClosed()
    {
        var guard = CreateGuard(
            allowedInitiatorUrls: ["*.example.se", "exa mple.se", "", "*", "*.example.se"]);

        var status = guard.GetInitiatorConfigurationStatus();

        Assert.Equal(0, status.ValidCount);
        Assert.Equal(["*.example.se", "exa mple.se", "*"], status.InvalidEntries);
        Assert.True(status.FailsClosed);
    }

    [Fact]
    public void GetInitiatorConfigurationStatus_MixedEntries_ReportsValidCountAndInvalidEntries()
    {
        var guard = CreateGuard(
            allowedInitiatorUrls: [AllowedInitiator, "*.example.se"]);

        var status = guard.GetInitiatorConfigurationStatus();

        Assert.Equal(1, status.ValidCount);
        Assert.Equal(["*.example.se"], status.InvalidEntries);
        Assert.False(status.FailsClosed);
    }

    [Fact]
    public void GetInitiatorConfigurationStatus_RelativeAndHostOnlyEntries_AreValid()
    {
        var guard = CreateGuard(
            allowedInitiatorUrls:
            [
                "/app",
                "webclient.example",
                "https://web.example",
                "http://web.example:8080/path"
            ]);

        var status = guard.GetInitiatorConfigurationStatus();

        Assert.Equal(4, status.ValidCount);
        Assert.Empty(status.InvalidEntries);
        Assert.False(status.FailsClosed);
    }

    [Fact]
    public void GetInitiatorConfigurationStatus_WildcardSchemeEntry_CountsInvalidAndFailsClosed()
    {
        var guard = CreateGuard(allowedInitiatorUrls: ["https://*.example.se"]);

        var status = guard.GetInitiatorConfigurationStatus();

        Assert.Equal(0, status.ValidCount);
        Assert.Equal(["https://*.example.se"], status.InvalidEntries);
        Assert.True(status.FailsClosed);
    }

    [Fact]
    public void GetInitiatorConfigurationStatus_ImplausibleHostEntry_IsInvalidAndFailsClosed()
    {
        var guard = CreateGuard(allowedInitiatorUrls: ["-a"]);

        var status = guard.GetInitiatorConfigurationStatus();

        Assert.Equal(0, status.ValidCount);
        Assert.Equal(["-a"], status.InvalidEntries);
        Assert.True(status.FailsClosed);
    }

    [Fact]
    public void GetInitiatorConfigurationStatus_HostPortAndIpv6Entries_AreValid()
    {
        var guard = CreateGuard(
            allowedInitiatorUrls:
            [
                "host:8080",
                "localhost:8443",
                "[::1]:8443"
            ]);

        var status = guard.GetInitiatorConfigurationStatus();

        Assert.Equal(3, status.ValidCount);
        Assert.Empty(status.InvalidEntries);
        Assert.False(status.FailsClosed);
    }

    [Fact]
    public void GetInitiatorConfigurationStatus_HostPortWithPathEntry_IsValid()
    {
        var guard = CreateGuard(
            allowedInitiatorUrls:
            [
                "host:8080/path"
            ]);

        var status = guard.GetInitiatorConfigurationStatus();

        Assert.Equal(1, status.ValidCount);
        Assert.Empty(status.InvalidEntries);
        Assert.False(status.FailsClosed);
    }

    [Fact]
    public void GetInitiatorConfigurationStatus_EmptyOrBlankEntries_ReportsNotFailsClosed()
    {
        var logger = new ListLogger<WebClientHandoffGuard>();
        foreach (var configuration in new string[][] { [], [""], ["  ", "\t"] })
        {
            var guard = CreateGuard(allowedInitiatorUrls: configuration, logger: logger);

            var status = guard.GetInitiatorConfigurationStatus();

            Assert.Equal(0, status.ValidCount);
            Assert.Empty(status.InvalidEntries);
            Assert.False(status.FailsClosed);
        }

        Assert.Empty(logger.Warnings);
    }

    [Fact]
    public void GetInitiatorConfigurationStatus_FollowsOptionsMonitorChanges()
    {
        var options = new ODVGatewayOptions
        {
            WebClientHandoff = new WebClientHandoffOptions
            {
                AllowedInitiatorUrls = ["*.example.se"]
            }
        };
        var monitor = new MutableOptionsMonitor<ODVGatewayOptions>(options);
        var guard = new WebClientHandoffGuard(monitor, new ListLogger<WebClientHandoffGuard>());

        Assert.True(guard.GetInitiatorConfigurationStatus().FailsClosed);

        options.WebClientHandoff.AllowedInitiatorUrls = [AllowedInitiator, "*"];
        var status = guard.GetInitiatorConfigurationStatus();

        Assert.False(status.FailsClosed);
        Assert.Equal(1, status.ValidCount);
        Assert.Equal(["*"], status.InvalidEntries);
    }

    private sealed class MutableOptionsMonitor<T> : IOptionsMonitor<T>
    {
        public MutableOptionsMonitor(T value)
        {
            CurrentValue = value;
        }

        public T CurrentValue { get; set; }

        public T Get(string? name)
        {
            return CurrentValue;
        }

        public IDisposable? OnChange(Action<T, string?> listener)
        {
            return null;
        }
    }

    private sealed class ListLogger<T> : ILogger<T>
    {
        private readonly List<(LogLevel Level, string Message)> _entries = [];

        public IReadOnlyList<string> Warnings =>
            _entries
                .Where(entry => entry.Level == LogLevel.Warning)
                .Select(entry => entry.Message)
                .ToArray();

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
            _entries.Add((logLevel, formatter(state, exception)));
        }
    }
}
