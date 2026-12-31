using System.Reflection;

namespace ODVGateway.Services;

// The official ODVGateway application version: <Version> in
// Directory.Build.props, baked into this assembly as
// AssemblyInformationalVersionAttribute. This is deliberately NOT the OMP
// artifact version in omp-components.json; the two lines are independent.
// Resolved from this assembly (the one containing Program), never from
// Assembly.GetEntryAssembly(), which under test is the test host.
public static class GatewayVersion
{
    private static readonly string CachedValue = Resolve();

    public static string Value => CachedValue;

    public static string StripBuildMetadataSuffix(string? informationalVersion)
    {
        if (string.IsNullOrEmpty(informationalVersion))
        {
            return string.Empty;
        }

        var plus = informationalVersion.IndexOf('+', StringComparison.Ordinal);
        return plus < 0 ? informationalVersion : informationalVersion.Substring(0, plus);
    }

    private static string Resolve()
    {
        var assembly = typeof(GatewayVersion).Assembly;
        var informationalVersion = assembly
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        return StripBuildMetadataSuffix(informationalVersion) is { Length: > 0 } stripped
            ? stripped
            : assembly.GetName().Version?.ToString() ?? string.Empty;
    }
}
