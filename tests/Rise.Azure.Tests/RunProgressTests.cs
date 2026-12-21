using System.Diagnostics;
using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Runner;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class RunProgressTests
{
    private const string PublicSubscription =
        "00000000-0000-0000-0000-000000000000";

    [TestMethod]
    public async Task LiveLog_ContainsSanitizedHttpErrorExcerpt()
    {
        var path = Path.Combine(
            AppContext.BaseDirectory,
            "http-error-calls.log");
        File.Delete(path);
        var output = new StringWriter();
        ArmHttpEvidence? completed = null;
        var repeated = new string('x', 500);
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.BadRequest,
                $$"""
                {
                  "error": {
                    "code": "LinkedInvalidPropertyId",
                    "message": "Property id 'https://management.azure.com/subscriptions/{{PublicSubscription}}/resourceGroups/rg-proof/providers/Microsoft.Network/networkInterfaces/nic-proof' is invalid for subscription {{PublicSubscription}}. {{repeated}}"
                  }
                }
                """,
                ("x-ms-request-id", "request-linked-id")));
        try
        {
            using (var log = new RunLiveLog(path, output))
            using (var client = new ArmHttpClient(
                new FakeCredential(),
                handler,
                evidenceSink: evidence =>
                {
                    completed = evidence;
                    log.ArmCompleted(evidence);
                },
                requestStartedSink: log.ArmStarted))
            {
                await client.SendAsync(
                    HttpMethod.Put,
                    new Uri(
                        $"https://management.azure.com/subscriptions/{PublicSubscription}/resourceGroups/rg-proof/providers/Microsoft.Compute/virtualMachines/vm-proof?api-version={ArmApiVersions.Compute}"),
                    "{}");
            }

            var lines = File.ReadAllLines(path);
            var errorLine = lines.Single(
                line => line.Contains(
                    "status=400",
                    StringComparison.Ordinal));
            StringAssert.Contains(
                errorLine,
                "foutcode=LinkedInvalidPropertyId");
            StringAssert.Contains(
                errorLine,
                "bericht=\"Property id '<resource-id>' is invalid for subscription <id>.");
            var excerpt = errorLine[
                errorLine.IndexOf(
                    "bericht=\"",
                    StringComparison.Ordinal)..];
            Assert.IsFalse(
                excerpt.Contains(
                    "management.azure.com",
                    StringComparison.OrdinalIgnoreCase));
            Assert.IsFalse(
                excerpt.Contains(
                    PublicSubscription,
                    StringComparison.Ordinal));
            Assert.IsFalse(
                excerpt.Contains(
                    "fake-access-token",
                    StringComparison.Ordinal));
            Assert.IsNotNull(completed);
            Assert.AreEqual(
                "LinkedInvalidPropertyId",
                completed.ErrorCode);
            Assert.IsTrue(
                completed.ErrorMessage!.Length <= 300);
        }
        finally
        {
            File.Delete(path);
        }
    }

    [TestMethod]
    public void LiveLog_EmitsRunCommandFieldsAndSeatBlocker()
    {
        var path = Path.Combine(
            AppContext.BaseDirectory,
            "probe-diagnostics.log");
        File.Delete(path);
        try
        {
            using (var log = new RunLiveLog(
                path,
                new StringWriter(),
                new FixedTimeProvider(
                    new DateTimeOffset(
                        2026,
                        12,
                        20,
                        0,
                        0,
                        0,
                        TimeSpan.Zero))))
            {
                var output = new string('x', 100);
                log.Probe(
                    new RunCommandDiagnostic(
                        "vm-proof",
                        1,
                        new DateTimeOffset(
                            2026,
                            12,
                            20,
                            0,
                            0,
                            0,
                            TimeSpan.Zero),
                        "Succeeded",
                        "Succeeded",
                        0,
                        output
                            + "\nrise-probe-ok",
                        "warning",
                        true,
                        "geldig probebewijs"));
                log.Seat(
                    3,
                    1,
                    "Creating",
                    "CreateSubmitted",
                    "wacht op VM/probe-uitkomst");
            }

            var text = File.ReadAllText(path);
            StringAssert.Contains(
                text,
                "PROBE vm-proof poging=1");
            StringAssert.Contains(
                text,
                "provisioning=Succeeded");
            StringAssert.Contains(
                text,
                "execution=Succeeded");
            StringAssert.Contains(
                text,
                "exit=0");
            StringAssert.Contains(
                text,
                "bewijs=ja");
            StringAssert.Contains(
                text,
                "SEAT 3 poging=1");
            StringAssert.Contains(
                text,
                "wacht op VM/probe-uitkomst");
            var probeLine = File.ReadAllLines(path)[0];
            Assert.IsTrue(
                probeLine.Length < 500);
        }
        finally
        {
            File.Delete(path);
        }
    }

    [TestMethod]
    public void LiveLog_ArmGetIncludesSafeQueryOnly()
    {
        var path = Path.Combine(
            AppContext.BaseDirectory,
            "safe-query-calls.log");
        File.Delete(path);
        try
        {
            using (var log = new RunLiveLog(
                path,
                new StringWriter(),
                new FixedTimeProvider(
                    DateTimeOffset.Parse(
                        "2026-12-20T00:00:00Z",
                        System.Globalization.CultureInfo.InvariantCulture))))
            {
                log.ArmStarted(
                    new ArmHttpRequestStarted(
                        HttpMethod.Get,
                        "https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-proof/providers/Microsoft.Compute/virtualMachines/vm-proof/runCommands/probe?api-version=2026-04-01&$expand=instanceView&access_token=never-log",
                        DateTimeOffset.Parse(
                            "2026-12-20T00:00:00Z",
                            System.Globalization.CultureInfo.InvariantCulture)));
                log.ArmStarted(
                    new ArmHttpRequestStarted(
                        HttpMethod.Put,
                        "https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-proof/providers/Microsoft.Compute/virtualMachines/vm-proof/runCommands/probe?api-version=2026-04-01&$expand=instanceView",
                        DateTimeOffset.Parse(
                            "2026-12-20T00:00:00Z",
                            System.Globalization.CultureInfo.InvariantCulture)));
            }

            var lines = File.ReadAllLines(path);
            StringAssert.Contains(
                lines[0],
                "api=2026-04-01 query=$expand=instanceView");
            Assert.IsFalse(
                lines[0].Contains(
                    "access_token",
                    StringComparison.OrdinalIgnoreCase));
            Assert.IsFalse(
                lines[1].Contains(
                    "query=",
                    StringComparison.Ordinal));
        }
        finally
        {
            File.Delete(path);
        }
    }

    [TestMethod]
    public async Task LivePipeline_ReachesFirstNicWithinSecondsAndFlushesLog()
    {
        var configPath = CreateConfig(
            "rise-b2-pipeline-progress");
        var clock = new AdvancingTimeProvider(
            DateTimeOffset.Parse(
                "2026-12-20T00:00:00Z",
                System.Globalization.CultureInfo.InvariantCulture));
        var handler = new PipelineHandler(uri =>
        {
            if (uri.AbsolutePath.EndsWith(
                "/Microsoft.Compute/skus",
                StringComparison.Ordinal))
            {
                clock.Advance(TimeSpan.FromSeconds(5));
            }
            else if (uri.AbsolutePath.EndsWith(
                "/usages",
                StringComparison.Ordinal))
            {
                clock.Advance(
                    TimeSpan.FromMilliseconds(400));
            }
        });
        var output = new StringWriter();
        var error = new StringWriter();
        var stopwatch = Stopwatch.StartNew();
        try
        {
            var exitCode = await RiseRunApplication.RunAsync(
                [
                    "--config",
                    configPath,
                ],
                output,
                error,
                new RiseRunOptions
                {
                    ClientFactory = (
                        _,
                        requestStarted,
                        completed) =>
                        new ArmHttpClient(
                            new FakeCredential(),
                            handler,
                            timeout: TimeSpan.FromSeconds(5),
                            timeProvider: clock,
                            evidenceSink: completed,
                            delay: (delay, token) =>
                            {
                                token.ThrowIfCancellationRequested();
                                clock.Advance(delay);
                                return Task.CompletedTask;
                            },
                            requestStartedSink: requestStarted),
                    AllowedSubscriptionsPath =
                        Path.Combine(
                            AppContext.BaseDirectory,
                            "allowed-subscriptions.json"),
                    Delay = (delay, token) =>
                    {
                        token.ThrowIfCancellationRequested();
                        clock.Advance(delay);
                        return Task.CompletedTask;
                    },
                    TimeProvider = clock,
                    WatchdogTimeout =
                        TimeSpan.FromSeconds(5),
                });
            stopwatch.Stop();

            var log = await File.ReadAllTextAsync(
                CallsLogPath(configPath, "rise-b2-pipeline-progress"));
            Assert.IsTrue(
                handler.FirstNicObserved,
                log[
                    Math.Max(
                        0,
                        log.Length - 8_000)..]);
            var nicIndex = log.IndexOf(
                "/networkInterfaces/",
                StringComparison.Ordinal);
            Assert.IsTrue(nicIndex >= 0);
            var tickBeforeNic = TickLinesBefore(
                log[..nicIndex]);
            var firstNicTick = tickBeforeNic.Count == 0
                ? 0
                : tickBeforeNic.Max();
            Assert.IsTrue(
                firstNicTick is >= 1 and <= 3,
                $"First NIC was sent in tick {firstNicTick}; log tail: {log[Math.Max(0, log.Length - 8_000)..]}");
            Assert.IsTrue(
                log[..nicIndex].Contains(
                    "calls VirtualMachine=2",
                    StringComparison.Ordinal));
            Assert.IsFalse(
                log[..nicIndex].Contains(
                    "calls ComputeUsage",
                    StringComparison.Ordinal));
            Assert.IsFalse(
                log[..nicIndex].Contains(
                    "calls ComputeSku",
                    StringComparison.Ordinal));
            Assert.AreEqual(1, exitCode, error.ToString());
            Assert.IsTrue(
                stopwatch.Elapsed < TimeSpan.FromSeconds(5),
                $"The first NIC took {stopwatch.Elapsed}.");
            StringAssert.Contains(
                log,
                "Resource group gemaakt:");
            StringAssert.Contains(
                log,
                "VNet gemaakt:");
            StringAssert.Contains(
                log,
                "K1 opgehaald:");
            StringAssert.Contains(
                log,
                "Plan gemaakt:");
            StringAssert.Contains(
                log,
                "Tick ");
            StringAssert.Contains(
                log,
                "Opruimen voltooid.");
            StringAssert.Contains(
                log,
                "PUT /subscriptions/");
            StringAssert.Contains(
                log,
                "status=201");
            StringAssert.Contains(
                log,
                "request=request-1");
            StringAssert.Contains(
                log,
                "api=2026-05-01");
            Assert.IsFalse(
                log.Contains(
                    "?api-version",
                    StringComparison.Ordinal));
            Assert.IsFalse(
                log.Contains(
                    "fake-access-token",
                    StringComparison.Ordinal));
            StringAssert.Contains(
                output.ToString(),
                "ARM-start PUT");
        }
        finally
        {
            DeleteRunFiles(
                configPath,
                "rise-b2-pipeline-progress");
        }
    }

    [TestMethod]
    public async Task Watchdog_CancelsNeverAnsweringArmHandlerAndStillCleansUp()
    {
        var configPath = CreateConfig(
            "rise-b2-watchdog");
        var handler = new NeverAnsweringSkuHandler();
        var output = new StringWriter();
        var error = new StringWriter();
        var stopwatch = Stopwatch.StartNew();
        try
        {
            var exitCode = await RiseRunApplication.RunAsync(
                [
                    "--config",
                    configPath,
                ],
                output,
                error,
                new RiseRunOptions
                {
                    ClientFactory = (
                        _,
                        requestStarted,
                        completed) =>
                        new ArmHttpClient(
                            new FakeCredential(),
                            handler,
                            timeout: TimeSpan.FromMinutes(5),
                            evidenceSink: completed,
                            requestStartedSink: requestStarted),
                    AllowedSubscriptionsPath =
                        Path.Combine(
                            AppContext.BaseDirectory,
                            "allowed-subscriptions.json"),
                    Delay = (_, token) =>
                    {
                        token.ThrowIfCancellationRequested();
                        return Task.CompletedTask;
                    },
                    WatchdogTimeout =
                        TimeSpan.FromMilliseconds(100),
                    WatchdogDelay = Task.Delay,
                });
            stopwatch.Stop();

            Assert.AreEqual(1, exitCode, error.ToString());
            Assert.IsTrue(
                stopwatch.Elapsed < TimeSpan.FromSeconds(5),
                $"The watchdog took {stopwatch.Elapsed}.");
            var log = await File.ReadAllTextAsync(
                CallsLogPath(configPath, "rise-b2-watchdog"));
            StringAssert.Contains(
                log,
                "ARM-start GET /subscriptions/");
            StringAssert.Contains(
                log,
                "status=geannuleerd");
            StringAssert.Contains(
                log,
                "Opruimen voltooid.");
            StringAssert.Contains(
                error.ToString(),
                "watchdog");
        }
        finally
        {
            DeleteRunFiles(
                configPath,
                "rise-b2-watchdog");
        }
    }

    [TestMethod]
    public async Task StaticExpiredToken_StopsAndWritesManualCleanupFiles()
    {
        var configPath = CreateConfig(
            "rise-b2-static-token-expiry");
        var handler = new ExpiredTokenHandler();
        var output = new StringWriter();
        var error = new StringWriter();
        try
        {
            var exitCode = await RiseRunApplication.RunAsync(
                [
                    "--config",
                    configPath,
                ],
                output,
                error,
                new RiseRunOptions
                {
                    ClientFactory = (
                        _,
                        requestStarted,
                        completed) =>
                        new ArmHttpClient(
                            new StaticAccessTokenCredential(
                                "opaque-static-token"),
                            handler,
                            timeout: TimeSpan.FromSeconds(5),
                            evidenceSink: completed,
                            requestStartedSink: requestStarted),
                    AllowedSubscriptionsPath =
                        Path.Combine(
                            AppContext.BaseDirectory,
                            "allowed-subscriptions.json"),
                    Delay = (_, token) =>
                    {
                        token.ThrowIfCancellationRequested();
                        return Task.CompletedTask;
                    },
                });

            Assert.AreEqual(1, exitCode);
            StringAssert.Contains(
                error.ToString(),
                "Token verlopen of ongeldig");
            var directory =
                Path.GetDirectoryName(configPath)!;
            var cleanupNeeded = await File.ReadAllLinesAsync(
                Path.Combine(
                    directory,
                    "cleanup-needed.txt"));
            Assert.IsTrue(
                cleanupNeeded.Length >= 3);
            StringAssert.Contains(
                cleanupNeeded[0],
                "cleanup vereist handmatige actie");
            Assert.AreEqual(
                2,
                cleanupNeeded
                    .Skip(1)
                    .Count(line => line.StartsWith(
                        "rg-riseproof-",
                        StringComparison.Ordinal)));
            using var report = JsonDocument.Parse(
                await File.ReadAllTextAsync(
                    Path.Combine(
                        directory,
                        "rise-b2-static-token-expiry-report.json")));
            Assert.AreEqual(
                "ManualRequired",
                report.RootElement
                    .GetProperty("cleanupStatus")
                    .GetString());
            Assert.AreEqual(
                2,
                report.RootElement
                    .GetProperty(
                        "cleanupNeededResourceGroups")
                    .GetArrayLength());
            var log = await File.ReadAllTextAsync(
                CallsLogPath(
                    configPath,
                    "rise-b2-static-token-expiry"));
            StringAssert.Contains(
                log,
                "foutcode=ExpiredAuthenticationToken");
            StringAssert.Contains(
                log,
                "handmatige cleanup");
        }
        finally
        {
            DeleteRunFiles(
                configPath,
                "rise-b2-static-token-expiry");
            File.Delete(
                Path.Combine(
                    Path.GetDirectoryName(configPath)!,
                    "cleanup-needed.txt"));
        }
    }

    private static string CreateConfig(string examName)
    {
        var path = Path.Combine(
            AppContext.BaseDirectory,
            $"{examName}-run.json");
        File.WriteAllText(
            path,
            $$"""
            {
              "subscriptionId": "{{PublicSubscription}}",
              "examName": "{{examName}}",
              "owner": "rise-proof-owner",
              "seatCount": 8,
              "pools": [
                {
                  "region": "westeurope",
                  "zones": ["1"],
                  "vmSize": "Standard_B1s",
                  "pricePerHourUsd": 0.012
                },
                {
                  "region": "swedencentral",
                  "zones": ["1"],
                  "vmSize": "Standard_B1s",
                  "pricePerHourUsd": 0.012
                }
              ],
              "maxMinutes": 10,
              "tickIntervalSeconds": 2,
              "probeEnabled": true,
              "deleteAfter": "2026-12-21",
              "resourceGroupPrefix": "rg-riseproof-"
            }
            """,
            new UTF8Encoding(
                encoderShouldEmitUTF8Identifier: false));
        return path;
    }

    private static string CallsLogPath(
        string configPath,
        string examName) =>
        Path.Combine(
            Path.GetDirectoryName(configPath)!,
            $"{examName}-calls.log");

    private static void DeleteRunFiles(
        string configPath,
        string examName)
    {
        var directory = Path.GetDirectoryName(configPath)!;
        File.Delete(configPath);
        File.Delete(
            Path.Combine(
                directory,
                $"{examName}-calls.log"));
        File.Delete(
            Path.Combine(
                directory,
                $"{examName}-events.jsonl"));
        File.Delete(
            Path.Combine(
                directory,
                $"{examName}-report.json"));
        File.Delete(
            Path.Combine(
                directory,
                $"{examName}-report.txt"));
    }

    private class PipelineHandler : HttpMessageHandler
    {
        private readonly Action<Uri>? observeRequest;
        private int requestNumber;

        public PipelineHandler(
            Action<Uri>? observeRequest = null)
        {
            this.observeRequest = observeRequest;
        }

        public bool FirstNicObserved { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            observeRequest?.Invoke(request.RequestUri!);
            var path = request.RequestUri!.AbsolutePath;
            var number = Interlocked.Increment(
                ref requestNumber);
            if (request.Method == HttpMethod.Delete
                && path.Contains(
                    "/resourceGroups/",
                    StringComparison.Ordinal)
                && !path.Contains(
                    "/providers/",
                    StringComparison.Ordinal))
            {
                return Task.FromResult(
                    Json(HttpStatusCode.NotFound, "{}", number));
            }

            if (request.Method == HttpMethod.Put
                && path.Contains(
                    "/networkInterfaces/",
                    StringComparison.Ordinal))
            {
                FirstNicObserved = true;
                throw new FirstNicReachedException();
            }

            if (request.Method == HttpMethod.Put
                && path.Contains(
                    "/resourceGroups/",
                    StringComparison.Ordinal)
                && !path.Contains(
                    "/providers/",
                    StringComparison.Ordinal))
            {
                return Task.FromResult(
                    Json(
                        HttpStatusCode.OK,
                        """{"properties":{"provisioningState":"Succeeded"}}""",
                        number));
            }

            if (request.Method == HttpMethod.Put
                && path.Contains(
                    "/virtualNetworks/",
                    StringComparison.Ordinal))
            {
                var response = Json(
                    HttpStatusCode.Created,
                    """{"properties":{"provisioningState":"Updating"}}""",
                    number);
                response.Headers.TryAddWithoutValidation(
                    "Azure-AsyncOperation",
                    $"https://management.azure.com/operations/vnet-{number}");
                response.Headers.TryAddWithoutValidation(
                    "Retry-After",
                    "1");
                return Task.FromResult(response);
            }

            if (request.Method == HttpMethod.Get
                && path.StartsWith(
                    "/operations/",
                    StringComparison.Ordinal))
            {
                return Task.FromResult(
                    Json(
                        HttpStatusCode.OK,
                        """{"status":"Succeeded"}""",
                        number));
            }

            if (path.Contains(
                "/usages",
                StringComparison.Ordinal))
            {
                return Task.FromResult(
                    Json(
                        HttpStatusCode.OK,
                        """{"value":[{"currentValue":0,"limit":20,"name":{"value":"cores"}}]}""",
                        number));
            }

            if (path.EndsWith(
                "/Microsoft.Compute/skus",
                StringComparison.Ordinal))
            {
                return Task.FromResult(
                    Json(
                        HttpStatusCode.OK,
                        """
                        {
                          "value": [
                            {
                              "name": "Standard_B1s",
                              "resourceType": "virtualMachines",
                              "family": "standardBSFamily",
                              "locations": ["westeurope", "swedencentral"],
                              "capabilities": [
                                {"name": "vCPUs", "value": "1"},
                                {"name": "HyperVGenerations", "value": "V2"}
                              ],
                              "restrictions": [],
                              "locationInfo": [
                                {"location": "westeurope", "zones": ["1"]},
                                {"location": "swedencentral", "zones": ["1"]}
                              ]
                            }
                          ]
                        }
                        """,
                        number));
            }

            if (request.RequestUri.Host.Equals(
                "prices.azure.com",
                StringComparison.OrdinalIgnoreCase))
            {
                return Task.FromResult(
                    Json(
                        HttpStatusCode.OK,
                        $$"""
                        {
                          "Items": [
                            {
                              "armSkuName": "Standard_B1s",
                              "armRegionName": "{{(path.Contains("swedencentral", StringComparison.Ordinal) ? "swedencentral" : "westeurope")}}",
                              "priceType": "Consumption",
                              "productName": "Virtual Machines BS Series",
                              "meterName": "B1s",
                              "retailPrice": 0.012
                            }
                          ]
                        }
                        """,
                        number));
            }

            if (request.Method == HttpMethod.Get
                && path.EndsWith(
                    "/Microsoft.Compute/virtualMachines",
                    StringComparison.Ordinal))
            {
                return Task.FromResult(
                    Json(
                        HttpStatusCode.OK,
                        """{"value":[]}""",
                        number));
            }

            return Task.FromException<HttpResponseMessage>(
                new InvalidOperationException(
                    $"Unexpected fake request: {request.Method} {request.RequestUri}"));
        }

        protected static HttpResponseMessage Json(
            HttpStatusCode status,
            string body,
            int requestNumber)
        {
            var response = QueueHandler.Json(
                status,
                body);
            response.Headers.TryAddWithoutValidation(
                "x-ms-request-id",
                requestNumber == 1
                    ? "request-1"
                    : $"request-{requestNumber}");
            return response;
        }
    }

    private sealed class NeverAnsweringSkuHandler :
        PipelineHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            if (request.Method == HttpMethod.Put
                && request.RequestUri!.AbsolutePath.Contains(
                    "/virtualNetworks/",
                    StringComparison.Ordinal))
            {
                return Json(
                    HttpStatusCode.OK,
                    """{"properties":{"provisioningState":"Succeeded"}}""",
                    1);
            }

            if (request.Method == HttpMethod.Get
                && request.RequestUri!.AbsolutePath.EndsWith(
                    "/Microsoft.Compute/skus",
                    StringComparison.Ordinal))
            {
                await Task.Delay(
                    Timeout.InfiniteTimeSpan,
                    cancellationToken);
            }

            return await base
                .SendAsync(
                    request,
                    cancellationToken)
                .ConfigureAwait(false);
        }
    }

    private sealed class ExpiredTokenHandler :
        HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            if (request.Method == HttpMethod.Put
                && path.Contains(
                    "/resourceGroups/",
                    StringComparison.Ordinal)
                && !path.Contains(
                    "/providers/",
                    StringComparison.Ordinal))
            {
                return Task.FromResult(
                    QueueHandler.Json(
                        HttpStatusCode.OK,
                        """{"properties":{"provisioningState":"Succeeded"}}"""));
            }

            if (request.Method == HttpMethod.Put
                && path.Contains(
                    "/virtualNetworks/",
                    StringComparison.Ordinal))
            {
                return Task.FromResult(
                    QueueHandler.Json(
                        HttpStatusCode.OK,
                        """{"properties":{"provisioningState":"Succeeded"}}"""));
            }

            if (request.Method == HttpMethod.Delete
                || request.Method == HttpMethod.Get)
            {
                return Task.FromResult(
                    QueueHandler.Json(
                        HttpStatusCode.Unauthorized,
                        """{"error":{"code":"ExpiredAuthenticationToken","message":"expired"}}"""));
            }

            return Task.FromException<HttpResponseMessage>(
                new InvalidOperationException(
                    $"Unexpected request {request.Method} {request.RequestUri}"));
        }
    }

    private sealed class FirstNicReachedException : Exception;

    private sealed class AdvancingTimeProvider(
        DateTimeOffset utc) : TimeProvider
    {
        private DateTimeOffset current = utc;

        public override DateTimeOffset GetUtcNow() => current;

        public void Advance(TimeSpan duration)
        {
            if (duration < TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(
                    nameof(duration));
            }

            current += duration;
        }
    }

    private sealed class FixedTimeProvider(
        DateTimeOffset utc) : TimeProvider
    {
        public override DateTimeOffset GetUtcNow() => utc;
    }

    private static IReadOnlyList<int> TickLinesBefore(
        string prefix)
    {
        var ticks = new List<int>();
        foreach (var line in prefix.Split(
            '\n',
            StringSplitOptions.RemoveEmptyEntries))
        {
            const string marker = "FASE Tick ";
            var start = line.IndexOf(
                marker,
                StringComparison.Ordinal);
            if (start < 0)
            {
                continue;
            }

            start += marker.Length;
            var end = line.IndexOf(
                " gestart.",
                start,
                StringComparison.Ordinal);
            if (end >= start
                && int.TryParse(
                    line[start..end],
                    out var tick))
            {
                ticks.Add(tick);
            }
        }

        return ticks;
    }
}
