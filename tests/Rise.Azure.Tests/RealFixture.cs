using System.Net;
using System.Text;
using System.Text.Json;

namespace Rise.Azure.Tests;

internal static class RealFixture
{
    public static string Read(string name) =>
        File.ReadAllText(
            Path.Combine(
                AppContext.BaseDirectory,
                "Fixtures",
                "real",
                name));

    public static HttpResponseMessage Response(
        string bodyName,
        string headersCase)
    {
        using var headersDocument = JsonDocument.Parse(
            Read("headers-real.json"));
        var entry = headersDocument.RootElement.GetProperty(headersCase);
        var response = new HttpResponseMessage(
            (HttpStatusCode)entry
                .GetProperty("statusCode")
                .GetInt32())
        {
            Content = new StringContent(
                Read(bodyName),
                Encoding.UTF8,
                "application/json"),
        };
        foreach (var header in entry
            .GetProperty("headers")
            .EnumerateObject())
        {
            var value = header.Value.GetString() ?? string.Empty;
            if (!response.Headers.TryAddWithoutValidation(
                header.Name,
                value))
            {
                response.Content.Headers.TryAddWithoutValidation(
                    header.Name,
                    value);
            }
        }

        return response;
    }
}
