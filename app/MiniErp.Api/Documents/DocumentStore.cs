using System.Security.Cryptography;

namespace MiniErp.Api.Documents;

public class DocumentStore(IConfiguration config)
{
    private readonly string _root = config["Documents:Root"] ?? "/data/documents";
    private readonly string _tenant = config["Tenant:Id"] ?? "local";

    public string FullPath(string relativePath) => Path.Combine(_root, _tenant, relativePath);

    public static string Sha256(byte[] bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));

    // Atomic write: temp file -> flush to disk -> rename into place.
    // A reader never sees a half-written document.
    public async Task WriteAsync(string relativePath, byte[] content, CancellationToken ct = default)
    {
        var full = FullPath(relativePath);
        Directory.CreateDirectory(Path.GetDirectoryName(full)!);
        var temp = $"{full}.tmp-{Guid.NewGuid():N}";

        await using (var fs = new FileStream(temp, FileMode.CreateNew, FileAccess.Write,
                                             FileShare.None, 4096, useAsync: true))
        {
            await fs.WriteAsync(content, ct);
            fs.Flush(flushToDisk: true);
        }

        File.Move(temp, full, overwrite: true);
    }
}