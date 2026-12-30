namespace Rise.Core.Network;

/// <summary>
/// Een aaneengesloten bereik van IPv4-adressen, van <see cref="First"/> tot en met
/// <see cref="Last"/>. De lezer is streng (vier getallen zonder voorloopnullen):
/// <see cref="System.Net.IPAddress"/> leest ook "1.2.3" en "010.0.0.1".
/// </summary>
public readonly record struct Ipv4Range(uint First, uint Last)
{
    public static Ipv4Range Parse(string text) =>
        TryParse(text, out var range)
            ? range
            : throw new FormatException($"'{text}' is not an IPv4 address, prefix or range.");

    /// <summary>Leest "a.b.c.d", "a.b.c.d/n" en "a.b.c.d-e.f.g.h".</summary>
    public static bool TryParse(string? text, out Ipv4Range range)
    {
        range = default;
        if (string.IsNullOrEmpty(text))
        {
            return false;
        }

        var dash = text.IndexOf('-');
        if (dash >= 0)
        {
            if (!TryAddress(text.AsSpan(0, dash), out var from)
                || !TryAddress(text.AsSpan(dash + 1), out var to)
                || from > to)
            {
                return false;
            }

            range = new Ipv4Range(from, to);
            return true;
        }

        var slash = text.IndexOf('/');
        var bits = 32;
        if (slash >= 0 && !TryNumber(text.AsSpan(slash + 1), 32, out bits))
        {
            return false;
        }

        if (!TryAddress(slash < 0 ? text : text.AsSpan(0, slash), out var address))
        {
            return false;
        }

        var mask = bits == 0 ? 0u : uint.MaxValue << (32 - bits);
        range = new Ipv4Range(address & mask, (address & mask) | ~mask);
        return true;
    }

    public bool Overlaps(Ipv4Range other) => First <= other.Last && other.First <= Last;

    public bool Contains(Ipv4Range other) => First <= other.First && other.Last <= Last;

    /// <summary>Waar als de bereiken samen dit hele bereik dekken.</summary>
    public bool IsCoveredBy(IEnumerable<Ipv4Range> others)
    {
        ulong next = First;
        foreach (var other in others.OrderBy(range => range.First))
        {
            if (other.First > next)
            {
                break;
            }

            if (other.Last >= next)
            {
                next = (ulong)other.Last + 1;
            }
        }

        return next > Last;
    }

    private static bool TryAddress(ReadOnlySpan<char> text, out uint address)
    {
        address = 0;
        for (var part = 0; part < 4; part++)
        {
            var end = part < 3 ? text.IndexOf('.') : text.Length;
            if (end < 0 || !TryNumber(text[..end], 255, out var value))
            {
                return false;
            }

            address = (address << 8) | (uint)value;
            text = part < 3 ? text[(end + 1)..] : [];
        }

        return true;
    }

    private static bool TryNumber(ReadOnlySpan<char> text, int maximum, out int value)
    {
        value = 0;
        if (text.Length is 0 or > 3 || (text.Length > 1 && text[0] == '0'))
        {
            return false;
        }

        foreach (var digit in text)
        {
            if (!char.IsAsciiDigit(digit))
            {
                return false;
            }

            value = (value * 10) + (digit - '0');
        }

        return value <= maximum;
    }
}
