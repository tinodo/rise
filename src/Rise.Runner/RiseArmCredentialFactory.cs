using System.Text.Json;
using Azure;
using Azure.Core;
using Azure.Identity;
using Rise.Azure;

namespace Rise.Runner;

public static class RiseArmCredentialFactory
{
    public static readonly TimeSpan ProcessTimeout =
        TimeSpan.FromSeconds(30);

    public const string AccessTokenEnvironmentVariable =
        "RISE_ARM_ACCESS_TOKEN";

    public static TokenCredential Create(
        string? accessToken,
        Func<TokenCredential>? fallbackFactory = null)
    {
        if (!string.IsNullOrWhiteSpace(accessToken))
        {
            return new StaticAccessTokenCredential(
                accessToken.Trim());
        }

        return (fallbackFactory ?? CreateDefaultCredential)();
    }

    public static TokenCredential Create(
        string subscriptionId,
        string? accessToken,
        TimeProvider? timeProvider = null)
    {
        if (!string.IsNullOrWhiteSpace(accessToken))
        {
            return new StaticAccessTokenCredential(
                accessToken.Trim(),
                timeProvider);
        }

        return new RiseSubscriptionCredentialChain(
            subscriptionId,
            timeProvider);
    }

    public static TokenCredential CreateDefaultCredential() =>
        new DefaultAzureCredential(
            new DefaultAzureCredentialOptions
            {
                ExcludeInteractiveBrowserCredential = true,
            });
}

public sealed class RiseSubscriptionCredentialChain :
    TokenCredential,
    IArmCredentialMetadata
{
    private static readonly TimeSpan RefreshMargin =
        TimeSpan.FromMinutes(5);

    private readonly (string Name, TokenCredential Credential)[]
        credentials;
    private readonly TimeProvider timeProvider;
    private readonly SemaphoreSlim gate = new(1, 1);
    private AccessToken? cachedToken;
    private string currentSource = "onbekend";

    public RiseSubscriptionCredentialChain(
        string subscriptionId,
        TimeProvider? timeProvider = null)
        : this(
            BuildCredentials(subscriptionId),
            timeProvider)
    {
    }

    public RiseSubscriptionCredentialChain(
        IReadOnlyList<(string Name, TokenCredential Credential)>
            credentials,
        TimeProvider? timeProvider = null)
    {
        ArgumentNullException.ThrowIfNull(credentials);
        if (credentials.Count == 0)
        {
            throw new ArgumentException(
                "At least one credential is required.",
                nameof(credentials));
        }

        this.credentials = credentials.ToArray();
        this.timeProvider = timeProvider ?? TimeProvider.System;
    }

    public string Source => currentSource;

    public bool CanRefresh => true;

    public bool ExpiryIsKnown => cachedToken is not null;

    public DateTimeOffset? KnownExpiresOn =>
        cachedToken?.ExpiresOn;

    public override AccessToken GetToken(
        TokenRequestContext requestContext,
        CancellationToken cancellationToken) =>
        GetTokenAsync(requestContext, cancellationToken)
            .AsTask()
            .GetAwaiter()
            .GetResult();

    public override async ValueTask<AccessToken>
        GetTokenAsync(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        await gate.WaitAsync(cancellationToken)
            .ConfigureAwait(false);
        try
        {
            var now = timeProvider.GetUtcNow();
            if (cachedToken is { } cached
                && cached.ExpiresOn - now > RefreshMargin)
            {
                return cached;
            }

            var failures = new List<string>();
            foreach (var candidate in credentials)
            {
                cancellationToken.ThrowIfCancellationRequested();
                try
                {
                    var token = await candidate.Credential
                        .GetTokenAsync(
                            requestContext,
                            cancellationToken)
                        .ConfigureAwait(false);
                    cachedToken = token;
                    currentSource = candidate.Name;
                    return token;
                }
                catch (CredentialUnavailableException
                    exception)
                {
                    failures.Add(
                        $"{candidate.Name}: {exception.Message}");
                }
                catch (AuthenticationFailedException
                    exception)
                {
                    failures.Add(
                        $"{candidate.Name}: {exception.Message}");
                }
            }

            throw new CredentialUnavailableException(
                "Geen credential in de RISE-ketting leverde een ARM-token. "
                    + string.Join("; ", failures));
        }
        finally
        {
            gate.Release();
        }
    }

    private static (
        string Name,
        TokenCredential Credential)[] BuildCredentials(
            string subscriptionId)
    {
        if (!Guid.TryParseExact(
            subscriptionId?.Trim(),
            "D",
            out _))
        {
            throw new ArgumentException(
                "The subscription ID must be a GUID.",
                nameof(subscriptionId));
        }

        return
        [
            (
                "az-cli",
                new AzureCliCredential(
                    new AzureCliCredentialOptions
                    {
                        Subscription = subscriptionId.Trim(),
                        ProcessTimeout =
                            RiseArmCredentialFactory.ProcessTimeout,
                    })),
            (
                "environment-credential",
                new EnvironmentCredential()),
            (
                "workload-identity",
                new WorkloadIdentityCredential()),
            (
                "managed-identity",
                new ManagedIdentityCredential(
                    new ManagedIdentityCredentialOptions())),
            (
                "visual-studio",
                new VisualStudioCredential()),
            (
                "visual-studio-code",
                new VisualStudioCodeCredential()),
            (
                "azure-powershell",
                new AzurePowerShellCredential(
                    new AzurePowerShellCredentialOptions
                    {
                        ProcessTimeout =
                            RiseArmCredentialFactory.ProcessTimeout,
                    })),
            (
                "azure-developer-cli",
                new AzureDeveloperCliCredential(
                    new AzureDeveloperCliCredentialOptions
                    {
                        ProcessTimeout =
                            RiseArmCredentialFactory.ProcessTimeout,
                    })),
        ];
    }
}

public sealed class StaticAccessTokenCredential :
    TokenCredential,
    IArmCredentialMetadata
{
    private static readonly TimeSpan UnknownExpiryLifetime =
        TimeSpan.FromMinutes(5);

    private readonly AccessToken accessToken;

    public StaticAccessTokenCredential(
        string token,
        TimeProvider? timeProvider = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(token);
        var clock = timeProvider ?? TimeProvider.System;
        var now = clock.GetUtcNow();
        KnownExpiresOn = ReadJwtExpiry(token);
        var expiry = KnownExpiresOn
            ?? now.Add(UnknownExpiryLifetime);
        if (expiry <= now)
        {
            throw new ArgumentException(
                "The supplied ARM access token is expired.",
                nameof(token));
        }

        accessToken = new AccessToken(
            token.Trim(),
            expiry);
    }

    public string Source => "RISE_ARM_ACCESS_TOKEN";

    public bool CanRefresh => false;

    public bool ExpiryIsKnown => KnownExpiresOn is not null;

    public DateTimeOffset? KnownExpiresOn { get; }

    public override AccessToken GetToken(
        TokenRequestContext requestContext,
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return accessToken;
    }

    public override ValueTask<AccessToken> GetTokenAsync(
        TokenRequestContext requestContext,
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return ValueTask.FromResult(accessToken);
    }

    private static DateTimeOffset? ReadJwtExpiry(string token)
    {
        var parts = token.Split('.');
        if (parts.Length < 2)
        {
            return null;
        }

        try
        {
            var payload = DecodeBase64Url(parts[1]);
            using var document = JsonDocument.Parse(payload);
            if (!document.RootElement.TryGetProperty(
                "exp",
                out var exp)
                || exp.ValueKind != JsonValueKind.Number
                || !exp.TryGetInt64(out var unixSeconds))
            {
                return null;
            }

            return DateTimeOffset.FromUnixTimeSeconds(unixSeconds);
        }
        catch (FormatException)
        {
            return null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static byte[] DecodeBase64Url(string value)
    {
        var normalized = value
            .Replace('-', '+')
            .Replace('_', '/');
        normalized += (normalized.Length % 4) switch
        {
            2 => "==",
            3 => "=",
            _ => string.Empty,
        };
        return Convert.FromBase64String(normalized);
    }
}
