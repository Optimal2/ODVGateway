using System.Text.Json.Serialization;

namespace ODVGateway.Models;

public sealed class WebClientSessionData
{
    public string? UserId { get; set; }

    public string? SessionId { get; set; }

    public string? AspxAuth { get; set; }

    // An explicit JSON null deserializes through this setter, so normalize it
    // to an empty list: a null list means "no ids", never a crash downstream.
    // The getter returns the backing field as-is; only the setter normalizes,
    // so the consumers' defensive null fallbacks stay reachable and testable.
    public List<string> CaseIds
    {
        get => _caseIds!;
        set => _caseIds = value ?? [];
    }

    private List<string>? _caseIds = [];
}

public sealed class WebClientPrepRequest
{
    public string? UserId { get; set; }

    public string? SessionId { get; set; }

    public string? AspxAuth { get; set; }

    // See CaseIds: explicit JSON null means "no documents".
    public List<WebClientPortableDocument> PortableDocuments
    {
        get => _portableDocuments!;
        set => _portableDocuments = value ?? [];
    }

    private List<WebClientPortableDocument>? _portableDocuments = [];
}

public sealed class WebClientPortableDocument
{
    public string? DocumentId { get; set; }

    public string? Created { get; set; }

    public string? Modified { get; set; }

    [JsonPropertyName("sourceid")]
    public string? SourceId { get; set; }

    // See CaseIds: explicit JSON null means "no metadata" / "no files".
    public List<WebClientMetadataField> MetaData
    {
        get => _metaData!;
        set => _metaData = value ?? [];
    }

    public List<string> FileData
    {
        get => _fileData!;
        set => _fileData = value ?? [];
    }

    private List<WebClientMetadataField>? _metaData = [];
    private List<string>? _fileData = [];
}

public sealed class WebClientMetadataField
{
    public string? Id { get; set; }

    public string? Value { get; set; }

    public string? LookupValue { get; set; }
}
