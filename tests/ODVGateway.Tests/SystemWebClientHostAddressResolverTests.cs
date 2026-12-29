using System.Net;
using ODVGateway.Services;

namespace ODVGateway.Tests;

public sealed class SystemWebClientHostAddressResolverTests
{
    [Theory]
    [InlineData("invalid host!")]
    [InlineData("127.0.0.1")]
    [InlineData("::1")]
    public void ResolveHost_InvalidHostName_IsNotResolvedOrCached(string host)
    {
        var calls = 0;
        var resolver = new SystemWebClientHostAddressResolver(_ =>
        {
            calls++;
            return [IPAddress.Parse("10.0.0.1")];
        });

        var result = resolver.ResolveHost(host);

        Assert.Empty(result);
        Assert.Equal(0, calls);
        Assert.Equal(0, resolver.CacheEntryCount);
    }

    [Fact]
    public void ResolveHost_TooLongHostName_IsNotResolved()
    {
        var calls = 0;
        var resolver = new SystemWebClientHostAddressResolver(_ =>
        {
            calls++;
            return [IPAddress.Parse("10.0.0.1")];
        });

        var result = resolver.ResolveHost(new string('a', 250) + ".example.org");

        Assert.Empty(result);
        Assert.Equal(0, calls);
    }

    [Fact]
    public void ResolveHost_ValidHostName_IsResolvedOnceAndCached()
    {
        var calls = 0;
        var resolver = new SystemWebClientHostAddressResolver(_ =>
        {
            calls++;
            return [IPAddress.Parse("10.0.0.1")];
        });

        var first = resolver.ResolveHost("odv.example.org");
        var second = resolver.ResolveHost("odv.example.org");

        Assert.Equal([IPAddress.Parse("10.0.0.1")], first);
        Assert.Equal(first, second);
        Assert.Equal(1, calls);
    }

    [Fact]
    public void ResolveHost_ManyDistinctNames_KeepsCacheBounded()
    {
        var resolver = new SystemWebClientHostAddressResolver(
            _ => [IPAddress.Parse("10.0.0.1")]);

        for (var i = 0; i < SystemWebClientHostAddressResolver.MaxCacheEntries + 100; i++)
        {
            resolver.ResolveHost($"host{i}.example.org");
        }

        Assert.True(
            resolver.CacheEntryCount <= SystemWebClientHostAddressResolver.MaxCacheEntries,
            $"Cache held {resolver.CacheEntryCount} entries, cap is {SystemWebClientHostAddressResolver.MaxCacheEntries}.");
    }
}
