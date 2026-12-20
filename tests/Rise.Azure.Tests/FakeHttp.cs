using System.Net;
using System.Text;
using Azure.Core;

namespace Rise.Azure.Tests;

internal sealed class FakeCredential : TokenCredential
{
    public override AccessToken GetToken(
        TokenRequestContext requestContext,
        CancellationToken cancellationToken) =>
        new("fake-access-token", DateTimeOffset.MaxValue);

    public override ValueTask<AccessToken> GetTokenAsync(
        TokenRequestContext requestContext,
        CancellationToken cancellationToken) =>
        ValueTask.FromResult(GetToken(requestContext, cancellationToken));
}

internal sealed class QueueHandler : HttpMessageHandler
{
    private readonly Queue<Func<HttpRequestMessage, HttpResponseMessage>>
        responses = new();

    public List<CapturedRequest> Requests { get; } = [];

    public QueueHandler(params Func<HttpRequestMessage, HttpResponseMessage>[]
        responders)
    {
        foreach (var responder in responders)
        {
            responses.Enqueue(responder);
        }
    }

    public void Enqueue(Func<HttpRequestMessage, HttpResponseMessage> responder) =>
        responses.Enqueue(responder);

    protected override async Task<HttpResponseMessage> SendAsync(
        HttpRequestMessage request,
        CancellationToken cancellationToken)
    {
        Requests.Add(new CapturedRequest(
            request.Method,
            request.RequestUri!,
            request.Headers.Authorization?.ToString(),
            request.Content is null
                ? null
                : await request.Content
                    .ReadAsStringAsync(cancellationToken)));
        if (responses.Count == 0)
        {
            throw new InvalidOperationException(
                "No fake HTTP response was configured.");
        }

        return responses.Dequeue()(request);
    }

    public static HttpResponseMessage Json(
        HttpStatusCode status,
        string body,
        params (string Name, string Value)[] headers)
    {
        var response = new HttpResponseMessage(status)
        {
            Content = new StringContent(
                body,
                Encoding.UTF8,
                "application/json"),
        };
        foreach (var (name, value) in headers)
        {
            response.Headers.TryAddWithoutValidation(name, value);
        }

        return response;
    }
}

internal sealed record CapturedRequest(
    HttpMethod Method,
    Uri Uri,
    string? Authorization,
    string? Body);
