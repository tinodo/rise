using System.Security.Cryptography;
using System.Text;

namespace Rise.Azure;

/// <summary>
/// Maakt per VM een vast beheerderswachtwoord voor Windows. Een herhaalde
/// PUT van dezelfde VM moet hetzelfde wachtwoord dragen: Azure weigert een
/// ander <c>osProfile.adminPassword</c> op een bestaande VM. Het wachtwoord
/// komt uit een geheim zaad en de naam van de VM; het wordt nergens bewaard of
/// gelogd. Wie de VM wil beheren, gebruikt Entra, niet dit wachtwoord.
/// </summary>
public sealed class WindowsAdminPasswordFactory
{
    public const int MinimumSeedBytes = 32;
    public const int PasswordLength = SHA256.HashSizeInBytes;

    private const string Lower = "abcdefghijkmnopqrstuvwxyz";
    private const string Upper = "ABCDEFGHJKLMNPQRSTUVWXYZ";
    private const string Digits = "23456789";
    private const string Symbols = "!#$%&*+-=?@^_";
    private const string All = Lower + Upper + Digits + Symbols;

    private readonly byte[] seed;

    public WindowsAdminPasswordFactory(ReadOnlySpan<byte> seed)
    {
        if (seed.Length < MinimumSeedBytes)
        {
            throw new ArgumentException(
                $"The seed holds at least {MinimumSeedBytes} bytes.",
                nameof(seed));
        }

        this.seed = seed.ToArray();
    }

    /// <summary>
    /// Een factory met een willekeurig zaad voor de duur van het proces.
    /// Een duurzame host bewaart het zaad zelf en geeft het door aan de
    /// constructor, zodat een herstart hetzelfde wachtwoord oplevert.
    /// </summary>
    public static WindowsAdminPasswordFactory CreateRandom() =>
        new(RandomNumberGenerator.GetBytes(MinimumSeedBytes));

    public string For(string resourceKey)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(resourceKey);
        var material = HMACSHA256.HashData(
            seed,
            Encoding.UTF8.GetBytes(resourceKey.Trim()));
        var characters = new char[PasswordLength];
        for (var index = 0; index < PasswordLength; index++)
        {
            characters[index] = All[material[index] % All.Length];
        }

        // Windows vraagt drie van vier tekenklassen; wij leggen er vier vast.
        characters[0] = Lower[material[0] % Lower.Length];
        characters[1] = Upper[material[1] % Upper.Length];
        characters[2] = Digits[material[2] % Digits.Length];
        characters[3] = Symbols[material[3] % Symbols.Length];
        return new string(characters);
    }
}
