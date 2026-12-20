using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Security.Cryptography;

namespace Rise.Azure;

public sealed class OpenSshPublicKeyFactory
{
    private readonly ConcurrentDictionary<string, string> keys =
        new(StringComparer.Ordinal);

    public string For(string resourceKey)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(resourceKey);
        return keys.GetOrAdd(
            resourceKey.Trim(),
            static _ =>
            {
                using var rsa = RSA.Create(2048);
                var parameters = rsa.ExportParameters(false);
                var payload = BuildSshRsaPayload(
                    parameters.Exponent!,
                    parameters.Modulus!);
                return $"ssh-rsa {Convert.ToBase64String(payload)}";
            });
    }

    private static byte[] BuildSshRsaPayload(
        byte[] exponent,
        byte[] modulus)
    {
        var algorithm = "ssh-rsa"u8;
        var mpExponent = ToMpInt(exponent);
        var mpModulus = ToMpInt(modulus);
        using var stream = new MemoryStream();
        WriteLengthPrefixed(stream, algorithm);
        WriteLengthPrefixed(stream, mpExponent);
        WriteLengthPrefixed(stream, mpModulus);
        return stream.ToArray();
    }

    private static byte[] ToMpInt(byte[] magnitude)
    {
        var leading = 0;
        while (leading < magnitude.Length
            && magnitude[leading] == 0)
        {
            leading++;
        }

        var length = magnitude.Length - leading;
        var extra = length > 0
            && (magnitude[leading] & 0x80) != 0
            ? 1
            : 0;
        var result = new byte[length + extra];
        magnitude.AsSpan(leading).CopyTo(result.AsSpan(extra));
        return result;
    }

    private static void WriteLengthPrefixed(
        Stream stream,
        ReadOnlySpan<byte> value)
    {
        Span<byte> length = stackalloc byte[sizeof(uint)];
        BinaryPrimitives.WriteUInt32BigEndian(
            length,
            checked((uint)value.Length));
        stream.Write(length);
        stream.Write(value);
    }
}
