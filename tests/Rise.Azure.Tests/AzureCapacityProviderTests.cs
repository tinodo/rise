using System.Net;
using System.Diagnostics;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class AzureCapacityProviderTests
{
    private const string SubscriptionId =
        "00000000-0000-0000-0000-000000000001";

    [TestMethod]
    public async Task GetAsync_CombinesQuotaSkuAndLinuxRetailPrice()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """
                {
                  "value": [
                    {
                      "currentValue": 4,
                      "limit": 20,
                      "name": {
                        "value": "cores",
                        "localizedValue": "Total Regional vCPUs"
                      }
                    }
                  ]
                }
                """),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """
                {
                  "value": [
                    {
                      "name": "Standard_B1s",
                      "resourceType": "virtualMachines",
                      "family": "standardBSFamily",
                      "locations": ["westeurope"],
                      "capabilities": [
                        {"name": "vCPUs", "value": "1"},
                        {"name": "HyperVGenerations", "value": "V1,V2"}
                      ],
                      "restrictions": [],
                      "locationInfo": [
                        {
                          "location": "westeurope",
                          "zones": ["1", "2", "3"]
                        }
                      ]
                    }
                  ]
                }
                """),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """
                {
                  "Items": [
                    {
                      "armSkuName": "Standard_B1s",
                      "armRegionName": "westeurope",
                      "type": "Consumption",
                      "productName": "Virtual Machines BS Series Windows",
                      "meterName": "B1s Windows",
                      "retailPrice": 0.02
                    },
                    {
                      "armSkuName": "Standard_B1s",
                      "armRegionName": "westeurope",
                      "type": "Consumption",
                      "productName": "Virtual Machines BS Series",
                      "meterName": "B1s Spot",
                      "retailPrice": 0.003
                    },
                    {
                      "armSkuName": "Standard_B1s",
                      "armRegionName": "westeurope",
                      "type": "Consumption",
                      "productName": "Virtual Machines BS Series",
                      "meterName": "B1s Low Priority",
                      "retailPrice": 0.002
                    },
                    {
                      "armSkuName": "Standard_B1s",
                      "armRegionName": "westeurope",
                      "type": "Consumption",
                      "productName": "Virtual Machines BS Series",
                      "meterName": "B1s",
                      "retailPrice": 0.012
                    }
                  ],
                  "NextPageLink": null
                }
                """));
        var profiles = new AzureSkuProfileStore();
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler);
        var provider = new AzureCapacityProvider(
            client,
            [Scope()],
            profiles,
            new AzureCapacityProviderOptions(
                new Dictionary<string, decimal>
                {
                    ["Standard_B1s"] = 0.1m,
                }),
            new FixedTimeProvider(
                new DateTimeOffset(
                    2026,
                    12,
                    20,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        var result = await provider.GetAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        var answer = result.Value?.Single();
        Assert.AreEqual(16L, answer?.FreeQuotaVCpus);
        Assert.AreEqual(1, answer?.VCpusPerVm);
        Assert.AreEqual(true, answer?.HasEntitlement);
        Assert.AreEqual(false, answer?.Restricted);
        Assert.AreEqual(true, answer?.ImageReplicaReady);
        Assert.AreEqual(true, answer?.SubnetProven);
        Assert.AreEqual(0.012m, answer?.PricePerHourUsd);
        StringAssert.StartsWith(
            answer?.PriceSource,
            "Azure Retail Prices API");
        Assert.IsTrue(
            profiles.Get(Pool()).SupportsGeneration2);
        Assert.AreEqual(3, handler.Requests.Count);
        StringAssert.Contains(
            handler.Requests[2].Uri.AbsoluteUri,
            "prices.azure.com");
        Assert.IsNull(handler.Requests[2].Authorization);
        StringAssert.Contains(
            handler.Requests[0].Uri.AbsoluteUri,
            ArmApiVersions.ComputeUsages);
        StringAssert.Contains(
            handler.Requests[1].Uri.AbsoluteUri,
            ArmApiVersions.ComputeSkus);
        StringAssert.Contains(
            Uri.UnescapeDataString(
                handler.Requests[2].Uri.Query),
            "priceType eq 'Consumption'");
        StringAssert.Contains(
            Uri.UnescapeDataString(
                handler.Requests[2].Uri.Query),
            "armSkuName eq 'Standard_B1s'");
    }

    [TestMethod]
    public async Task GetAsync_UsesFixedFallbackAndCachesIt()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"value":[{"currentValue":0,"limit":20,"name":{"value":"cores"}}]}"""),
            _ => SkuResponse(),
            _ => QueueHandler.Json(
                HttpStatusCode.ServiceUnavailable,
                "{}"),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"value":[{"currentValue":0,"limit":20,"name":{"value":"cores"}}]}"""),
            _ => SkuResponse());
        var provider = new AzureCapacityProvider(
            new ArmHttpClient(new FakeCredential(), handler),
            [Scope()],
            new AzureSkuProfileStore(),
            new AzureCapacityProviderOptions(
                new Dictionary<string, decimal>
                {
                    ["Standard_B1s"] = 0.025m,
                }),
            new FixedTimeProvider(
                DateTimeOffset.Parse(
                    "2026-12-20T00:00:00Z",
                    System.Globalization.CultureInfo.InvariantCulture)));

        var first = await provider.GetAsync(
            Request(),
            CancellationToken.None);
        var second = await provider.GetAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(first.Succeeded);
        Assert.IsTrue(second.Succeeded);
        Assert.AreEqual(
            0.025m,
            first.Value?.Single().PricePerHourUsd);
        StringAssert.Contains(
            first.Value?.Single().PriceSource,
            "configured fixed estimate");
        Assert.AreEqual(3, handler.Requests.Count);
        Assert.AreEqual(
            first.Value?.Single().PriceSource,
            second.Value?.Single().PriceSource);
    }

    [TestMethod]
    public async Task GetAsync_OverstatesQuotaAboveActualRegionalLimit()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"value":[{"currentValue":18,"limit":20,"name":{"value":"cores"}}]}"""),
            _ => SkuResponse(),
            _ => PriceResponse());
        var provider = new AzureCapacityProvider(
            new ArmHttpClient(new FakeCredential(), handler),
            [Scope()],
            new AzureSkuProfileStore(),
            new AzureCapacityProviderOptions(
                fallbackPricesPerVmSize:
                    new Dictionary<string, decimal>
                    {
                        ["Standard_B1s"] = 0.012m,
                    },
                overstateFreeVCpus:
                    new Dictionary<string, long>
                    {
                        ["westeurope"] = 40,
                    }));

        var result = await provider.GetAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(40L, result.Value?.Single().FreeQuotaVCpus);
    }

    [TestMethod]
    public async Task GetAsync_TakesTheLowerOfRegionalAndFamilyQuotaAndTheGivenClass()
    {
        foreach (var (regional, family, expected) in new[]
        {
            (0, 8, 2L),
            (18, 0, 2L),
        })
        {
            var handler = new QueueHandler(
                _ => QueueHandler.Json(
                    HttpStatusCode.OK,
                    $$$"""
                    {"value":[
                      {"currentValue":{{{regional}}},"limit":20,"name":{"value":"cores"}},
                      {"currentValue":{{{family}}},"limit":10,"name":{"value":"standardBSFamily"}}
                    ]}
                    """),
                _ => SkuResponse(),
                _ => PriceResponse());
            var provider = new AzureCapacityProvider(
                new ArmHttpClient(new FakeCredential(), handler),
                [Scope()],
                new AzureSkuProfileStore(),
                new AzureCapacityProviderOptions(
                    equivalenceClass: "exam-one-class"));

            var result = await provider.GetAsync(
                Request(),
                CancellationToken.None);

            var answer = result.Value?.Single();
            Assert.AreEqual(expected, answer?.FreeQuotaVCpus);
            Assert.AreEqual("exam-one-class", answer?.EquivalenceClass);
        }
    }

    [TestMethod]
    public async Task GetAsync_UsesSkuRestrictionAndVcpuCapability()
    {
        var restrictedSku = QueueHandler.Json(
            HttpStatusCode.OK,
            """
            {
              "value": [
                {
                  "name": "Standard_B1s",
                  "resourceType": "virtualMachines",
                  "family": "standardBSFamily",
                  "locations": ["westeurope"],
                  "capabilities": [
                    {"name": "vCPUs", "value": "2"},
                    {"name": "HyperVGenerations", "value": "V1"}
                  ],
                  "restrictions": [{"type": "Location"}],
                  "locationInfo": []
                }
              ]
            }
            """);
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"value":[{"currentValue":0,"limit":20,"name":{"value":"cores"}}]}"""),
            _ => restrictedSku,
            _ => PriceResponse());
        var profiles = new AzureSkuProfileStore();
        var provider = new AzureCapacityProvider(
            new ArmHttpClient(new FakeCredential(), handler),
            [Scope()],
            profiles);

        var result = await provider.GetAsync(
            Request(),
            CancellationToken.None);

        var answer = result.Value?.Single();
        Assert.AreEqual(false, answer?.HasEntitlement);
        Assert.AreEqual(true, answer?.Restricted);
        Assert.AreEqual(2, answer?.VCpusPerVm);
        Assert.AreEqual(false, profiles.Get(Pool()).SupportsGeneration2);
    }

    [TestMethod]
    public async Task GetAsync_ReadsTheDiskControllersAndNetworkingOfTheSize()
    {
        foreach (var (capability, scsi, nvme, networking) in new[]
        {
            (string.Empty, true, false, string.Empty),
            ("SCSI", true, false, "False"),
            ("SCSI, NVMe", true, true, "True"),
            ("NVMe", false, true, "True"),
        })
        {
            var controllers = capability.Length == 0
                ? string.Empty
                : $$""",{"name": "DiskControllerTypes", "value": "{{capability}}"}""";
            var accelerated = networking.Length == 0
                ? string.Empty
                : $$""",{"name": "AcceleratedNetworkingEnabled", "value": "{{networking}}"}""";
            var handler = new QueueHandler(
                _ => QueueHandler.Json(
                    HttpStatusCode.OK,
                    """{"value":[{"currentValue":0,"limit":20,"name":{"value":"cores"}}]}"""),
                _ => QueueHandler.Json(
                    HttpStatusCode.OK,
                    $$"""
                    {
                      "value": [
                        {
                          "name": "Standard_B1s",
                          "resourceType": "virtualMachines",
                          "family": "standardBSFamily",
                          "locations": ["westeurope"],
                          "capabilities": [
                            {"name": "vCPUs", "value": "1"},
                            {"name": "HyperVGenerations", "value": "V2"}{{controllers}}{{accelerated}}
                          ],
                          "restrictions": [],
                          "locationInfo": [
                            {"location": "westeurope", "zones": ["1"]}
                          ]
                        }
                      ]
                    }
                    """),
                _ => PriceResponse());
            var profiles = new AzureSkuProfileStore();
            var provider = new AzureCapacityProvider(
                new ArmHttpClient(new FakeCredential(), handler),
                [Scope()],
                profiles);

            var result = await provider.GetAsync(
                Request(),
                CancellationToken.None);

            Assert.IsTrue(result.Succeeded, capability);
            Assert.AreEqual(scsi, profiles.Get(Pool()).SupportsScsi, capability);
            Assert.AreEqual(nvme, profiles.Get(Pool()).SupportsNvme, capability);
            Assert.AreEqual(
                networking == "True",
                profiles.Get(Pool()).SupportsAcceleratedNetworking,
                capability);
        }
    }

    [TestMethod]
    public async Task GetAsync_CachesUsageTwentySecondsAndSkuFifteenMinutes()
    {
        var clock = new ManualTimeProvider(
            DateTimeOffset.Parse(
                "2026-12-20T00:00:00Z",
                System.Globalization.CultureInfo.InvariantCulture));
        var handler = new RoutingK1Handler(clock);
        var provider = CreateRoutingProvider(handler, clock);

        var first = await provider.GetAsync(
            RequestAt(clock.GetUtcNow()),
            CancellationToken.None);
        clock.Advance(TimeSpan.FromSeconds(5));
        var warm = await provider.GetAsync(
            RequestAt(clock.GetUtcNow()),
            CancellationToken.None);

        Assert.IsTrue(first.Succeeded);
        Assert.IsTrue(warm.Succeeded);
        Assert.AreEqual(1, handler.UsageCalls);
        Assert.AreEqual(1, handler.SkuCalls);
        Assert.AreEqual(1, handler.PriceCalls);

        clock.Advance(TimeSpan.FromSeconds(16));
        await provider.GetAsync(
            RequestAt(clock.GetUtcNow()),
            CancellationToken.None);
        Assert.AreEqual(2, handler.UsageCalls);
        Assert.AreEqual(1, handler.SkuCalls);
        Assert.AreEqual(1, handler.PriceCalls);

        clock.Advance(TimeSpan.FromMinutes(15));
        await provider.GetAsync(
            RequestAt(clock.GetUtcNow()),
            CancellationToken.None);
        Assert.AreEqual(3, handler.UsageCalls);
        Assert.AreEqual(2, handler.SkuCalls);
        Assert.AreEqual(1, handler.PriceCalls);
    }

    [TestMethod]
    public async Task GetAsync_InvalidatesK1AfterQuotaAndSkuFailure()
    {
        var clock = new ManualTimeProvider(
            DateTimeOffset.Parse(
                "2026-12-20T00:00:00Z",
                System.Globalization.CultureInfo.InvariantCulture));
        var handler = new RoutingK1Handler(clock);
        var provider = CreateRoutingProvider(handler, clock);
        await provider.GetAsync(
            RequestAt(clock.GetUtcNow()),
            CancellationToken.None);

        Assert.IsFalse(
            provider.InvalidateAfterFailure(
                Pool(),
                "AuthorizationFailed",
                "denied"));
        Assert.IsTrue(
            provider.InvalidateAfterFailure(
                Pool(),
                "OperationNotAllowed",
                "Total Regional Cores quota exceeded"));
        await provider.GetAsync(
            RequestAt(clock.GetUtcNow()),
            CancellationToken.None);
        Assert.AreEqual(2, handler.UsageCalls);
        Assert.AreEqual(2, handler.SkuCalls);

        Assert.IsTrue(
            provider.InvalidateAfterFailure(
                Pool(),
                "SkuNotAvailable",
                "size is unavailable"));
        await provider.GetAsync(
            RequestAt(clock.GetUtcNow()),
            CancellationToken.None);
        Assert.AreEqual(3, handler.UsageCalls);
        Assert.AreEqual(3, handler.SkuCalls);
        Assert.AreEqual(1, handler.PriceCalls);
    }

    [TestMethod]
    public async Task GetAsync_ParallelWarmK1CompletesUnderOneSecond()
    {
        var clock = new ManualTimeProvider(
            DateTimeOffset.Parse(
                "2026-12-20T00:00:00Z",
                System.Globalization.CultureInfo.InvariantCulture));
        var handler = new RoutingK1Handler(
            clock,
            simulateDelays: true,
            requireConcurrentArmReads: true);
        var provider = CreateRoutingProvider(handler, clock);

        var coldAt = clock.GetUtcNow();
        await provider.GetAsync(
            RequestAt(coldAt),
            CancellationToken.None);
        Assert.IsTrue(
            clock.GetUtcNow() - coldAt
                >= TimeSpan.FromSeconds(5));
        Assert.IsTrue(handler.ConcurrentArmReadsObserved);

        var warmStopwatch = Stopwatch.StartNew();
        var callsBefore = handler.TotalCalls;
        var warm = await provider.GetAsync(
            RequestAt(clock.GetUtcNow()),
            CancellationToken.None);
        warmStopwatch.Stop();

        Assert.IsTrue(warm.Succeeded);
        Assert.IsTrue(
            warmStopwatch.Elapsed < TimeSpan.FromSeconds(1));
        Assert.AreEqual(callsBefore, handler.TotalCalls);
        Assert.AreEqual(
            0,
            warm.CallCosts.Sum(cost => cost.Count));
    }

    [TestMethod]
    public void CapacityOptions_CapUsageCacheAtTwentySeconds()
    {
        Assert.Throws<ArgumentOutOfRangeException>(
            () => new AzureCapacityProviderOptions(
                usageCacheLifetime:
                    TimeSpan.FromSeconds(21)));
    }

    private static HttpResponseMessage SkuResponse() =>
        QueueHandler.Json(
            HttpStatusCode.OK,
            """
            {
              "value": [
                {
                  "name": "Standard_B1s",
                  "resourceType": "virtualMachines",
                  "family": "standardBSFamily",
                  "locations": ["westeurope"],
                  "capabilities": [
                    {"name": "vCPUs", "value": "1"},
                    {"name": "HyperVGenerations", "value": "V2"}
                  ],
                  "restrictions": [],
                  "locationInfo": [
                    {"location": "westeurope", "zones": ["1", "2"]}
                  ]
                }
              ]
            }
            """);

    private static HttpResponseMessage PriceResponse() =>
        QueueHandler.Json(
            HttpStatusCode.OK,
            """
            {
              "Items": [
                {
                  "armSkuName": "Standard_B1s",
                  "armRegionName": "westeurope",
                  "type": "Consumption",
                  "productName": "Virtual Machines BS Series",
                  "meterName": "B1s",
                  "retailPrice": 0.012
                }
              ],
              "NextPageLink": null
            }
            """);

    private static CapacityRequest Request() =>
        new(
            "exam-one",
            [Pool()],
            DateTimeOffset.Parse(
                "2026-12-20T00:00:00Z",
                System.Globalization.CultureInfo.InvariantCulture));

    private static CapacityRequest RequestAt(
        DateTimeOffset requiredAtUtc) =>
        new(
            "exam-one",
            [Pool()],
            requiredAtUtc);

    private static PoolKey Pool() =>
        new(
            SubscriptionId,
            "westeurope",
            "1",
            "Standard_B1s");

    private static AzureDeploymentScope Scope() =>
        new(
            SubscriptionId,
            "westeurope",
            "rg-riseproof-exam",
            $"/subscriptions/{SubscriptionId}/resourceGroups/rg-riseproof-exam/providers/Microsoft.Network/virtualNetworks/rise-vnet/subnets/rise-subnet",
            "exam-one",
            "2026-12-20",
            "rise-proof-owner");

    private sealed class FixedTimeProvider(
        DateTimeOffset utc) : TimeProvider
    {
        public override DateTimeOffset GetUtcNow() => utc;
    }

    private static AzureCapacityProvider CreateRoutingProvider(
        RoutingK1Handler handler,
        TimeProvider clock) =>
        new(
            new ArmHttpClient(
                new FakeCredential(),
                handler,
                timeProvider: clock),
            [Scope()],
            new AzureSkuProfileStore(),
            new AzureCapacityProviderOptions(
                fallbackPricesPerVmSize:
                    new Dictionary<string, decimal>
                    {
                        ["Standard_B1s"] = 0.012m,
                    }),
            clock);

    private sealed class ManualTimeProvider(
        DateTimeOffset utc) : TimeProvider
    {
        private DateTimeOffset current = utc;

        public override DateTimeOffset GetUtcNow()
        {
            lock (this)
            {
                return current;
            }
        }

        public void Advance(TimeSpan duration)
        {
            if (duration < TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(
                    nameof(duration));
            }

            lock (this)
            {
                current += duration;
            }
        }
    }

    private sealed class RoutingK1Handler : HttpMessageHandler
    {
        private readonly ManualTimeProvider clock;
        private readonly bool simulateDelays;
        private readonly bool requireConcurrentArmReads;
        private readonly TaskCompletionSource concurrentReads =
            new(
                TaskCreationOptions
                    .RunContinuationsAsynchronously);
        private int activeArmReads;
        private int usageCalls;
        private int skuCalls;
        private int priceCalls;

        public RoutingK1Handler(
            ManualTimeProvider clock,
            bool simulateDelays = false,
            bool requireConcurrentArmReads = false)
        {
            this.clock = clock;
            this.simulateDelays = simulateDelays;
            this.requireConcurrentArmReads =
                requireConcurrentArmReads;
        }

        public int UsageCalls => usageCalls;

        public int SkuCalls => skuCalls;

        public int PriceCalls => priceCalls;

        public int TotalCalls =>
            usageCalls + skuCalls + priceCalls;

        public bool ConcurrentArmReadsObserved { get; private set; }

        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            if (path.EndsWith(
                "/usages",
                StringComparison.Ordinal))
            {
                Interlocked.Increment(ref usageCalls);
                await ArmBarrierAsync(
                    cancellationToken).ConfigureAwait(false);
                if (simulateDelays)
                {
                    clock.Advance(
                        TimeSpan.FromMilliseconds(400));
                }

                Interlocked.Decrement(ref activeArmReads);
                return QueueHandler.Json(
                    HttpStatusCode.OK,
                    """{"value":[{"currentValue":0,"limit":20,"name":{"value":"cores"}}]}""");
            }

            if (path.EndsWith(
                "/Microsoft.Compute/skus",
                StringComparison.Ordinal))
            {
                Interlocked.Increment(ref skuCalls);
                await ArmBarrierAsync(
                    cancellationToken).ConfigureAwait(false);
                if (simulateDelays)
                {
                    clock.Advance(
                        TimeSpan.FromSeconds(5));
                }

                Interlocked.Decrement(ref activeArmReads);
                return SkuResponse();
            }

            Interlocked.Increment(ref priceCalls);
            return PriceResponse();
        }

        private async Task ArmBarrierAsync(
            CancellationToken cancellationToken)
        {
            var active = Interlocked.Increment(
                ref activeArmReads);
            if (active >= 2)
            {
                ConcurrentArmReadsObserved = true;
                concurrentReads.TrySetResult();
            }

            if (!requireConcurrentArmReads)
            {
                await Task.Yield();
                return;
            }

            using var timeout = CancellationTokenSource
                .CreateLinkedTokenSource(
                    cancellationToken);
            timeout.CancelAfter(
                TimeSpan.FromSeconds(2));
            await concurrentReads.Task
                .WaitAsync(timeout.Token)
                .ConfigureAwait(false);
        }
    }
}
