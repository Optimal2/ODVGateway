using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;

namespace ODVGateway.Tests;

public sealed class StaticFileCacheTests
{
    [Theory]
    [InlineData("odv.config.js")]
    [InlineData("odv.site.config.js")]
    public async Task MutableDistFiles_AreNotCached(string fileName)
    {
        await AssertCacheControl(fileName, "no-store");
    }

    [Fact]
    public async Task HashedDistAsset_RemainsImmutable()
    {
        await AssertCacheControl("assets/app.abc123.js", "public, max-age=31536000, immutable");
    }

    // OpenDocViewer v2.14.0 fetches the pdf.js worker script before pdf.js uses it
    // and requires a script content type. The gateway serves the viewer's dist
    // itself, so the viewer's own web.config MIME mapping does not apply here.
    [Fact]
    public async Task ModuleScript_IsServedAsJavaScript()
    {
        using var response = await GetDistFile("assets/pdf.worker.min-abc123.mjs");

        Assert.True(response.IsSuccessStatusCode);
        Assert.Equal("text/javascript", response.Content.Headers.ContentType?.MediaType);
    }

    private static async Task AssertCacheControl(string relativePath, string expected)
    {
        using var response = await GetDistFile(relativePath);

        Assert.True(response.IsSuccessStatusCode);
        Assert.Equal(expected, response.Headers.CacheControl?.ToString());
    }

    private static async Task<HttpResponseMessage> GetDistFile(string relativePath)
    {
        var distPath = Path.Join(Path.GetTempPath(), "odvgateway-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(Path.Join(distPath, "assets"));
        File.WriteAllText(Path.Join(distPath, "index.html"), "<!doctype html><html></html>");
        File.WriteAllText(Path.Join(distPath, "odv.config.js"), "window.odvConfig = {};");
        File.WriteAllText(Path.Join(distPath, "odv.site.config.js"), "window.odvSiteConfig = {};");
        File.WriteAllText(Path.Join(distPath, "assets", "app.abc123.js"), "console.log('asset');");
        File.WriteAllText(Path.Join(distPath, "assets", "pdf.worker.min-abc123.mjs"), "export {};");

        try
        {
            using var factory = new StaticFileFactory(distPath);
            using var client = factory.CreateClient();

            return await client.GetAsync("/" + relativePath, TestContext.Current.CancellationToken);
        }
        finally
        {
            Directory.Delete(distPath, recursive: true);
        }
    }

    private sealed class StaticFileFactory(string distPath) : WebApplicationFactory<Program>
    {
        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Test");
            builder.ConfigureAppConfiguration((_, configuration) => configuration.AddInMemoryCollection(
                new Dictionary<string, string?>
                {
                    ["ODVGateway:OpenDocViewerDistPath"] = distPath,
                    ["ODVGateway:RequireExplicitOpenDocViewerDistPath"] = "true"
                }));
        }
    }
}
