using System.Text.Json;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using ODVGateway.Options;

namespace ODVGateway.Tests;

/// <summary>
/// The configuration binder appends a configured array to the options class's
/// default array. A site file that repeats the defaults then listed every
/// entry twice in <c>/health</c> (seen on a 0.1.46 installation whose site file
/// carried the eight extensions of 0.1.45).
/// </summary>
public sealed class ConfiguredListDuplicatesTests
{
    private static readonly string[] SiteExtensions =
        ["tif", "tiff", "jpg", "jpeg", "png", "bmp", "gif", "webp"];

    [Fact]
    public async Task Health_ListsEachConfiguredExtensionOnce()
    {
        var distPath = Path.Join(Path.GetTempPath(), "odvgateway-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(distPath);
        File.WriteAllText(Path.Join(distPath, "index.html"), "<!doctype html><html></html>");

        try
        {
            using var factory = new SiteListFactory(distPath);
            using var client = factory.CreateClient();

            var json = await client.GetStringAsync("/health", TestContext.Current.CancellationToken);

            using var document = JsonDocument.Parse(json);
            foreach (var section in new[] { "inlineSources", "remoteInlineSources" })
            {
                var extensions = document.RootElement.GetProperty(section).GetProperty("extensions")
                    .EnumerateArray()
                    .Select(element => element.GetString())
                    .ToArray();

                Assert.Equal(
                    extensions.Distinct(StringComparer.OrdinalIgnoreCase).Count(),
                    extensions.Length);
                Assert.Equal(new InlineSourceOptions().Extensions.Length, extensions.Length);
                Assert.Contains("jxl", extensions);
                Assert.Contains("tif", extensions);
            }
        }
        finally
        {
            Directory.Delete(distPath, recursive: true);
        }
    }

    [Fact]
    public void RemoveDuplicateListEntries_KeepsFirstOccurrenceAndOrder()
    {
        var options = new ODVGatewayOptions();
        options.InlineSources.Extensions = ["tif", "jxl", "TIF", " ", "site-only", "jxl"];
        options.RemoteInlineSources.Extensions = ["png", "png"];
        options.RemoteInlineSources.AspxAuthCookieNames = [".ASPXAUTH", "ASPXAUTH", ".ASPXAUTH", "ASPXAUTH"];
        options.RemoteInlineSources.SessionCookieNames = ["ASP.NET_SessionId", "ASP.NET_SessionId"];

        options.RemoveDuplicateListEntries();

        Assert.Equal(["tif", "jxl", "site-only"], options.InlineSources.Extensions);
        Assert.Equal(["png"], options.RemoteInlineSources.Extensions);
        Assert.Equal([".ASPXAUTH", "ASPXAUTH"], options.RemoteInlineSources.AspxAuthCookieNames);
        Assert.Equal(["ASP.NET_SessionId"], options.RemoteInlineSources.SessionCookieNames);
    }

    private sealed class SiteListFactory(string distPath) : WebApplicationFactory<Program>
    {
        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Test");
            var settings = new Dictionary<string, string?>
            {
                ["ODVGateway:OpenDocViewerDistPath"] = distPath,
                ["ODVGateway:RequireExplicitOpenDocViewerDistPath"] = "true"
            };
            for (var index = 0; index < SiteExtensions.Length; index++)
            {
                settings[$"ODVGateway:InlineSources:Extensions:{index}"] = SiteExtensions[index];
                settings[$"ODVGateway:RemoteInlineSources:Extensions:{index}"] = SiteExtensions[index];
            }

            builder.ConfigureAppConfiguration((_, configuration) => configuration.AddInMemoryCollection(settings));
        }
    }
}
