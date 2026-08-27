using System.Buffers.Binary;
using System.IO.Compression;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Aerogel
{
    /// <summary>
    /// One file inside a package: a native library, a frontend asset, or the embedded
    /// microapp config. Offsets/sizes are relative to the start of the container's blob
    /// region (right after the manifest), not the start of the file on disk.
    /// </summary>
    internal sealed class PackageEntry
    {
        public required string Name { get; set; }
        public required string Kind { get; set; } // "native" | "asset" | "config"
        public required long Offset { get; set; }
        public required long CompressedSize { get; set; }
        public required long UncompressedSize { get; set; }
        public required bool Compressed { get; set; }
        public string? ContentType { get; set; }
    }

    internal sealed class PackageManifest
    {
        public List<PackageEntry> Entries { get; set; } = new();
    }

    [JsonSerializable(typeof(PackageManifest))]
    internal partial class PackageManifestContext : JsonSerializerContext
    {
    }

    /// <summary>
    /// Builds a self-extracting diskspace package: the aerogel host binary, byte-for-byte,
    /// followed by a gzip container (native lib + frontend dist + embedded config JSON),
    /// followed by a small footer so the running binary can find its own appended data.
    ///
    ///   [aerogel binary bytes]
    ///   [container: magic | version | manifestLen | manifest JSON | blobs]
    ///   [footer: u64 containerOffset | u32 magic("AERG") | u32 version(1)]   <- always last 16 bytes
    /// </summary>
    internal static class PackageWriter
    {
        private const uint Magic = 0x47524541; // "AERG" little-endian
        private const uint Version = 1;
        private const int FooterSize = 16;

        public static void BuildSelfExtracting(
            string aerogelBinaryPath, string nativeLibPath, string frontendDistDir,
            string embeddedConfigJson, string outputPath)
        {
            var entries = new List<PackageEntry>();
            using var blobs = new MemoryStream();

            AppendEntry(entries, blobs, "native/" + Path.GetFileName(nativeLibPath),
                "native", File.ReadAllBytes(nativeLibPath), contentType: null);

            var distRoot = Path.GetFullPath(frontendDistDir);
            foreach (var file in Directory.EnumerateFiles(distRoot, "*", SearchOption.AllDirectories))
            {
                var relName = Path.GetRelativePath(distRoot, file).Replace(Path.DirectorySeparatorChar, '/');
                AppendEntry(entries, blobs, relName, "asset", File.ReadAllBytes(file),
                    Util.GetMimeType(Path.GetExtension(file)));
            }

            AppendEntry(entries, blobs, "config", "config",
                Encoding.UTF8.GetBytes(embeddedConfigJson), "application/json");

            var manifestJson = JsonSerializer.SerializeToUtf8Bytes(
                new PackageManifest { Entries = entries }, PackageManifestContext.Default.PackageManifest);

            using var output = new FileStream(outputPath, FileMode.Create, FileAccess.Write);
            using (var binary = File.OpenRead(aerogelBinaryPath))
                binary.CopyTo(output);

            var containerOffset = output.Position;

            Span<byte> header = stackalloc byte[12];
            BinaryPrimitives.WriteUInt32LittleEndian(header[0..4], Magic);
            BinaryPrimitives.WriteUInt32LittleEndian(header[4..8], Version);
            BinaryPrimitives.WriteUInt32LittleEndian(header[8..12], (uint)manifestJson.Length);
            output.Write(header);
            output.Write(manifestJson);
            blobs.Position = 0;
            blobs.CopyTo(output);

            Span<byte> footer = stackalloc byte[FooterSize];
            BinaryPrimitives.WriteUInt64LittleEndian(footer[0..8], (ulong)containerOffset);
            BinaryPrimitives.WriteUInt32LittleEndian(footer[8..12], Magic);
            BinaryPrimitives.WriteUInt32LittleEndian(footer[12..16], Version);
            output.Write(footer);
            output.Flush();
            output.Dispose();

            if (!OperatingSystem.IsWindows())
            {
                File.SetUnixFileMode(outputPath,
                    UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute |
                    UnixFileMode.GroupRead | UnixFileMode.GroupExecute |
                    UnixFileMode.OtherRead | UnixFileMode.OtherExecute);
            }
        }

        private static void AppendEntry(
            List<PackageEntry> entries, MemoryStream blobs, string name, string kind,
            byte[] rawBytes, string? contentType)
        {
            var offset = blobs.Position;
            var gz = Util.TryGzip(rawBytes);
            bool compressed = gz != null;
            var toWrite = compressed ? gz!.GetBuffer().AsSpan(0, (int)gz!.Length) : rawBytes;

            blobs.Write(toWrite);
            gz?.Dispose();

            entries.Add(new PackageEntry
            {
                Name = name,
                Kind = kind,
                Offset = offset,
                CompressedSize = toWrite.Length,
                UncompressedSize = rawBytes.Length,
                Compressed = compressed,
                ContentType = contentType,
            });
        }
    }

    /// <summary>
    /// Reads a package built by PackageWriter — either a self-extracting binary (opened via
    /// OpenSelfPackaged()) or a plain container. Decompresses each requested asset on demand,
    /// with no caching, so repeated reads of the same asset each pay the gunzip cost.
    /// </summary>
    internal sealed class PackageReader : IDisposable
    {
        private const uint Magic = 0x47524541;
        private const int FooterSize = 16;

        private readonly FileStream _file;
        private readonly long _blobRegionStart;
        private readonly Dictionary<string, PackageEntry> _entries;
        private string? _extractedNativeLibPath;

        private PackageReader(FileStream file, long blobRegionStart, Dictionary<string, PackageEntry> entries)
        {
            _file = file;
            _blobRegionStart = blobRegionStart;
            _entries = entries;
        }

        public static PackageReader Open(string filePath, long baseOffset = 0)
        {
            var file = new FileStream(filePath, FileMode.Open, FileAccess.Read);
            file.Position = baseOffset;

            Span<byte> header = stackalloc byte[12];
            file.ReadExactly(header);
            var magic = BinaryPrimitives.ReadUInt32LittleEndian(header[0..4]);
            if (magic != Magic)
                throw new InvalidDataException($"'{filePath}' is not an aerogel package (bad magic).");
            var manifestLen = (int)BinaryPrimitives.ReadUInt32LittleEndian(header[8..12]);

            var manifestBytes = new byte[manifestLen];
            file.ReadExactly(manifestBytes);
            var manifest = JsonSerializer.Deserialize(manifestBytes, PackageManifestContext.Default.PackageManifest)
                ?? throw new InvalidDataException("Failed to parse package manifest.");

            var blobRegionStart = baseOffset + 12 + manifestLen;
            var entries = manifest.Entries.ToDictionary(e => e.Name, e => e);
            return new PackageReader(file, blobRegionStart, entries);
        }

        /// <summary>
        /// Opens the currently-running executable as a self-extracting package, if it has the
        /// footer this format writes. Returns null for a plain, unmodified aerogel binary.
        /// </summary>
        public static PackageReader? OpenSelfPackaged()
        {
            var selfPath = Environment.ProcessPath;
            if (selfPath == null || !File.Exists(selfPath)) return null;

            var length = new FileInfo(selfPath).Length;
            if (length < FooterSize) return null;

            long containerOffset;
            using (var probe = new FileStream(selfPath, FileMode.Open, FileAccess.Read))
            {
                probe.Position = length - FooterSize;
                Span<byte> footer = stackalloc byte[FooterSize];
                probe.ReadExactly(footer);
                containerOffset = (long)BinaryPrimitives.ReadUInt64LittleEndian(footer[0..8]);
                var magic = BinaryPrimitives.ReadUInt32LittleEndian(footer[8..12]);
                if (magic != Magic) return null;
                if (containerOffset < 0 || containerOffset >= length) return null;
            }

            return Open(selfPath, containerOffset);
        }

        public byte[]? TryGetAsset(string relativePath)
        {
            var key = relativePath.TrimStart('/');
            if (!_entries.TryGetValue(key, out var entry) || entry.Kind != "asset") return null;
            return ReadEntry(entry);
        }

        public string? GetContentType(string relativePath)
        {
            var key = relativePath.TrimStart('/');
            return _entries.TryGetValue(key, out var entry) ? entry.ContentType : null;
        }

        public string? GetEmbeddedConfigJson()
        {
            if (!_entries.TryGetValue("config", out var entry) || entry.Kind != "config") return null;
            return Encoding.UTF8.GetString(ReadEntry(entry));
        }

        public string ExtractNativeLibToTempFile()
        {
            if (_extractedNativeLibPath != null) return _extractedNativeLibPath;

            var entry = _entries.Values.FirstOrDefault(e => e.Kind == "native")
                ?? throw new InvalidDataException("Package has no native library entry.");
            var bytes = ReadEntry(entry);

            var tempPath = Path.Combine(Path.GetTempPath(),
                "aerogel-pkg-" + Guid.NewGuid() + Path.GetExtension(entry.Name));
            File.WriteAllBytes(tempPath, bytes);
            _extractedNativeLibPath = tempPath;
            return tempPath;
        }

        private byte[] ReadEntry(PackageEntry entry)
        {
            _file.Position = _blobRegionStart + entry.Offset;
            var raw = new byte[entry.CompressedSize];
            _file.ReadExactly(raw);
            return entry.Compressed ? Util.Gunzip(raw, (int)entry.UncompressedSize) : raw;
        }

        public void Dispose()
        {
            _file.Dispose();
            if (_extractedNativeLibPath != null)
            {
                try { File.Delete(_extractedNativeLibPath); } catch { }
            }
        }
    }

    partial class Util
    {
        /// <summary>
        /// Gzips data, but only if it actually shrinks — callers fall back to storing the
        /// original bytes raw otherwise. Caller owns and disposes the returned stream.
        /// </summary>
        internal static MemoryStream? TryGzip(ReadOnlySpan<byte> data)
        {
            var output = new MemoryStream(data.Length / 2 + 64);
            using (var gz = new GZipStream(output, CompressionLevel.Fastest, leaveOpen: true))
            {
                gz.Write(data);
            }
            if (output.Length < data.Length) return output;
            output.Dispose();
            return null;
        }

        /// <summary>Inverse of TryGzip, into a buffer pre-sized to the known uncompressed length.</summary>
        internal static byte[] Gunzip(ReadOnlySpan<byte> compressed, int expectedLength)
        {
            var output = new byte[expectedLength];
            using var input = new MemoryStream(compressed.ToArray());
            using var gz = new GZipStream(input, CompressionMode.Decompress);
            int total = 0;
            while (total < expectedLength)
            {
                int n = gz.Read(output, total, expectedLength - total);
                if (n == 0) break;
                total += n;
            }
            return output;
        }
    }
}
