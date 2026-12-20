using System.Text.Json;
using Rise.Azure;

namespace Rise.Runner;

public sealed record SubscriptionAccessResult(
    bool Succeeded,
    int HttpStatus,
    string? DisplayName,
    string? State,
    string? ErrorCode);

public static class SubscriptionAccessChecker
{
    public static async Task<SubscriptionAccessResult> CheckAsync(
        ArmHttpClient client,
        string subscriptionId,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(client);
        var normalized = RunnerSafetyPolicy.NormalizeSubscriptionId(
            subscriptionId);
        var uri = new Uri(
            $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{normalized}?api-version={ArmApiVersions.Subscriptions}");
        var response = await client
            .SendAsync(
                HttpMethod.Get,
                uri,
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        if (!response.Succeeded)
        {
            return new SubscriptionAccessResult(
                false,
                response.StatusCodeNumber,
                null,
                null,
                response.ReadErrorCode());
        }

        using var document = JsonDocument.Parse(response.Body);
        var root = document.RootElement;
        var returnedSubscription = ReadString(
            root,
            "subscriptionId");
        if (!normalized.Equals(
            returnedSubscription,
            StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidDataException(
                "Azure returned a different subscription than the requested ID.");
        }

        return new SubscriptionAccessResult(
            true,
            response.StatusCodeNumber,
            ReadString(root, "displayName"),
            ReadString(root, "state"),
            null);
    }

    private static string? ReadString(
        JsonElement element,
        string propertyName) =>
        element.TryGetProperty(propertyName, out var value)
        && value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;
}
