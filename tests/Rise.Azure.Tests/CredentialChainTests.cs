using System.Text;
using Azure;
using Azure.Core;
using Azure.Identity;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Runner;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class CredentialChainTests
{
    private const string SubscriptionId =
        "00000000-0000-0000-0000-000000000001";

    [TestMethod]
    [DoNotParallelize]
    public async Task AzureCliCredential_UsesSubscriptionCachesAndRefreshes()
    {
        var directory = Path.Combine(
            AppContext.BaseDirectory,
            "fake-az-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        var oldPath = Environment.GetEnvironmentVariable("PATH");
        var argumentsPath = Path.Combine(
            directory,
            "arguments.txt");
        var scriptPath = Path.Combine(
            directory,
            "az.cmd");
        var token = "fake-az-token";
        var expiryUnix = new DateTimeOffset(
                2099,
                1,
                1,
                0,
                0,
                0,
                TimeSpan.Zero)
            .ToUnixTimeSeconds();
        await File.WriteAllTextAsync(
            scriptPath,
            "@echo off\r\n"
                + $">>\"{argumentsPath}\" echo %*\r\n"
                + $"echo {{\"accessToken\":\"{token}\",\"expiresOn\":\"2099-01-01 00:00:00.000000\",\"expires_on\":{expiryUnix},\"subscription\":\"{SubscriptionId}\",\"tenant\":\"00000000-0000-0000-0000-000000000002\",\"tokenType\":\"Bearer\"}}\r\n",
            new UTF8Encoding(
                encoderShouldEmitUTF8Identifier: false));
        var clock = new ManualTimeProvider(
            new DateTimeOffset(
                2098,
                12,
                31,
                23,
                0,
                0,
                TimeSpan.Zero));
        try
        {
            Environment.SetEnvironmentVariable(
                "PATH",
                directory
                    + Path.PathSeparator
                    + oldPath);
            var credential =
                (RiseSubscriptionCredentialChain)
                RiseArmCredentialFactory.Create(
                    SubscriptionId,
                    null,
                    clock);
            var context = new TokenRequestContext(
                ArmHttpClient.ManagementScopes);

            var first = await credential.GetTokenAsync(
                context,
                CancellationToken.None);
            var second = await credential.GetTokenAsync(
                context,
                CancellationToken.None);

            Assert.AreEqual(token, first.Token);
            Assert.AreEqual(second.Token, first.Token);
            Assert.AreEqual("az-cli", credential.Source);
            Assert.IsTrue(credential.ExpiryIsKnown);
            Assert.AreEqual(
                1,
                (await File.ReadAllLinesAsync(
                    argumentsPath)).Length);
            var arguments = await File.ReadAllTextAsync(
                argumentsPath);
            StringAssert.Contains(
                arguments,
                "--subscription");
            StringAssert.Contains(
                arguments,
                SubscriptionId);
            StringAssert.Contains(
                arguments,
                "https://management.azure.com");
            Assert.IsFalse(
                arguments.Contains(
                    token,
                    StringComparison.Ordinal));

            clock.Advance(TimeSpan.FromMinutes(56));
            await credential.GetTokenAsync(
                context,
                CancellationToken.None);
            Assert.AreEqual(
                2,
                (await File.ReadAllLinesAsync(
                    argumentsPath)).Length);
        }
        finally
        {
            Environment.SetEnvironmentVariable(
                "PATH",
                oldPath);
            Directory.Delete(
                directory,
                recursive: true);
        }
    }

    [TestMethod]
    public async Task SubscriptionCredentialChain_ReportsFallbackSource()
    {
        var clock = new ManualTimeProvider(
            new DateTimeOffset(
                2026,
                12,
                20,
                0,
                0,
                0,
                TimeSpan.Zero));
        var credential = new RiseSubscriptionCredentialChain(
            [
                (
                    "az-cli",
                    new UnavailableCredential()),
                (
                    "managed-identity",
                    new SourceTokenCredential(
                        "mi-token",
                        clock.GetUtcNow()
                            .AddMinutes(20))),
            ],
            clock);

        await credential.GetTokenAsync(
            new TokenRequestContext(
                ArmHttpClient.ManagementScopes),
            CancellationToken.None);

        Assert.AreEqual(
            "managed-identity",
            credential.Source);
        Assert.IsTrue(credential.CanRefresh);
        Assert.AreEqual(
            clock.GetUtcNow().AddMinutes(20),
            credential.KnownExpiresOn);
    }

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
            lock (this)
            {
                current += duration;
            }
        }
    }

    private sealed class UnavailableCredential :
        TokenCredential
    {
        public override AccessToken GetToken(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken) =>
            throw new CredentialUnavailableException(
                "not available");

        public override ValueTask<AccessToken> GetTokenAsync(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken) =>
            ValueTask.FromException<AccessToken>(
                new CredentialUnavailableException(
                    "not available"));
    }

    private sealed class SourceTokenCredential(
        string token,
        DateTimeOffset expiry) : TokenCredential
    {
        public override AccessToken GetToken(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken) =>
            new(token, expiry);

        public override ValueTask<AccessToken> GetTokenAsync(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken) =>
            ValueTask.FromResult(
                GetToken(
                    requestContext,
                    cancellationToken));
    }
}
