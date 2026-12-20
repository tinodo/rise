using Azure.Core;

namespace Rise.Azure;

public interface IArmCredentialMetadata
{
    string Source { get; }

    bool CanRefresh { get; }

    bool ExpiryIsKnown { get; }

    DateTimeOffset? KnownExpiresOn { get; }
}

public sealed class ArmAuthenticationException : Exception
{
    public ArmAuthenticationException(
        string code,
        string message,
        string credentialSource,
        bool canRefresh)
        : base(message)
    {
        Code = code;
        CredentialSource = credentialSource;
        CanRefresh = canRefresh;
    }

    public string Code { get; }

    public string CredentialSource { get; }

    public bool CanRefresh { get; }
}
