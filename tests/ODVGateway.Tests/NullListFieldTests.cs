using System.Net;
using System.Reflection;
using System.Text;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using ODVGateway.Models;
using ODVGateway.Services;

namespace ODVGateway.Tests;

// Explicit JSON null for list fields must not produce an unhandled exception
// (HTTP 500). Rule: explicit null is normalized to an empty list, everywhere,
// so /prep stores a session, ?sessiondata decodes, and the bundle builds.
public sealed class NullListFieldTests
{
    [Fact]
    public async Task Prep_PortableDocumentsNull_Returns200()
    {
        using var factory = new NullListFieldGatewayFactory(distPath: null);
        using var client = factory.CreateClient();
        using var prep = new StringContent(
            """{"userId":"u1","sessionId":"s1","portableDocuments":null}""",
            Encoding.UTF8, "application/json");

        using var response = await client.PostAsync("/prep", prep, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
    }

    [Fact]
    public async Task Prep_FileDataNull_Returns200()
    {
        using var factory = new NullListFieldGatewayFactory(distPath: null);
        using var client = factory.CreateClient();
        using var prep = new StringContent(
            """{"userId":"u1","sessionId":"s1","portableDocuments":[{"documentId":"d1","fileData":null}]}""",
            Encoding.UTF8, "application/json");

        using var response = await client.PostAsync("/prep", prep, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
    }

    [Fact]
    public async Task Prep_MetaDataNull_BundleReturns200()
    {
        using var factory = new NullListFieldGatewayFactory(distPath: null);
        using var client = factory.CreateClient();
        using var prep = new StringContent(
            """{"userId":"u1","sessionId":"s1","portableDocuments":[{"documentId":"d1","metaData":null,"fileData":[]}]}""",
            Encoding.UTF8, "application/json");

        using var prepared = await client.PostAsync("/prep", prep, TestContext.Current.CancellationToken);
        Assert.Equal(HttpStatusCode.OK, prepared.StatusCode);
        var sessionKey = (await prepared.Content.ReadAsStringAsync(TestContext.Current.CancellationToken))
            .Split("\"sessionKey\":\"")[1].Split('"')[0];

        using var bundle = await client.GetAsync(
            "/bundle/" + Uri.EscapeDataString(sessionKey), TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, bundle.StatusCode);
    }

    [Fact]
    public async Task Viewer_CaseIdsNull_DoesNotReturn500()
    {
        using var factory = new NullListFieldGatewayFactory(distPath: null);
        using var client = factory.CreateClient();
        var sessionData = EncodeBase64Url("""{"userId":"u1","sessionId":"s1","caseIds":null}""");

        using var response = await client.GetAsync("/?sessiondata=" + sessionData, TestContext.Current.CancellationToken);

        Assert.NotEqual(HttpStatusCode.InternalServerError, response.StatusCode);
        Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);
    }

    [Fact]
    public void SessionKeyFactory_NullCaseIdsBackingField_NormalizedToEmptyByGetter()
    {
        var sessionData = new WebClientSessionData
        {
            UserId = "u1",
            SessionId = "s1",
            AspxAuth = "auth"
        };
        SetBackingFieldToNull(sessionData, "_caseIds");

        // The model getter normalizes a null backing field to an empty list,
        // so the consumer never sees null; its own null fallback stays in
        // place only as defence in depth.
        Assert.NotNull(sessionData.CaseIds);
        Assert.Empty(sessionData.CaseIds);

        var key = SessionKeyFactory.CreateHandoffLookupKey(sessionData);

        Assert.Equal(64, key.Length);
    }

    [Fact]
    public void SessionKeyFactory_NullPortableDocumentsBackingField_NormalizedToEmptyByGetter()
    {
        var prep = new WebClientPrepRequest
        {
            UserId = "u1",
            SessionId = "s1",
            AspxAuth = "auth"
        };
        SetBackingFieldToNull(prep, "_portableDocuments");
        Assert.NotNull(prep.PortableDocuments);
        Assert.Empty(prep.PortableDocuments);

        var key = SessionKeyFactory.CreateHandoffLookupKey(prep);

        Assert.Equal(64, key.Length);
    }

    [Fact]
    public void SessionStore_NullFileDataBackingField_NormalizedToEmptyByGetter()
    {
        using var factory = new NullListFieldGatewayFactory(distPath: null);
        var store = factory.Services.GetRequiredService<GatewaySessionStore>();
        var document = new WebClientPortableDocument { DocumentId = "d1" };
        SetBackingFieldToNull(document, "_fileData");
        Assert.NotNull(document.FileData);
        Assert.Empty(document.FileData);
        var prep = new WebClientPrepRequest
        {
            UserId = "u1",
            SessionId = "s1",
            PortableDocuments = [document]
        };

        var result = store.Store(prep);

        Assert.True(result.IsStored);
        Assert.NotNull(result.Session);
        Assert.Empty(result.Session!.SourceFiles);
    }

    private static void SetBackingFieldToNull(object instance, string fieldName)
    {
        var field = instance.GetType().GetField(fieldName, BindingFlags.Instance | BindingFlags.NonPublic);
        Assert.NotNull(field);
        field!.SetValue(instance, null);
        Assert.Null(field.GetValue(instance));
    }

    private static string EncodeBase64Url(string json)
    {
        return Convert.ToBase64String(Encoding.UTF8.GetBytes(json))
            .Replace('+', '-')
            .Replace('/', '_')
            .TrimEnd('=');
    }

    private sealed class NullListFieldGatewayFactory : WebApplicationFactory<Program>
    {
        private readonly string? _distPath;

        public NullListFieldGatewayFactory(string? distPath)
        {
            _distPath = distPath;
        }

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Test");
            builder.ConfigureAppConfiguration((_, configuration) =>
            {
                configuration.AddInMemoryCollection(new Dictionary<string, string?>
                {
                    ["ODVGateway:OpenDocViewerDistPath"] = _distPath ?? string.Empty,
                    ["ODVGateway:RequireExplicitOpenDocViewerDistPath"] = "true",
                    ["ODVGateway:UseBundleUrlHandoff"] = "true"
                });
            });
        }
    }
}
