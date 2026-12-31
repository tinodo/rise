using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Network;

namespace Rise.Core.Tests;

[TestClass]
public sealed class EgressCompilerTests
{
    [TestMethod]
    public void ImageManifestAndProofProfileCompileToAllowOnlyRules()
    {
        var compiled = EgressCompiler.Compile(ImageManifest(), Profile("""{ "packs": [], "sites": [] }"""));

        Assert.IsEmpty(compiled.Problems);
        var hosts = compiled.Rules.Application.SelectMany(rule => rule.TargetFqdns).ToList();
        CollectionAssert.Contains(hosts, "*.wvd.microsoft.com");
        CollectionAssert.DoesNotContain(hosts, "activation.sls.microsoft.com");
        Assert.HasCount(1, compiled.Rules.Application.Where(rule => rule.FqdnTags.Count > 0).ToList());
        var kms = compiled.Rules.Network.Where(rule => rule.Ports.Contains(1688)).ToList();
        Assert.HasCount(2, kms);
        Assert.IsTrue(kms.All(rule => rule.Protocol == "TCP"));
        var relay = compiled.Rules.Network.Single(rule => rule.Protocol == "UDP");
        Assert.AreEqual(EgressPlatform.RelayRange, relay.DestinationAddresses.Single());
        AssertNames(compiled.Rules);
    }

    [TestMethod]
    public void UsedPacksSitesAndProfileEndpointsAreAdded()
    {
        var profile = Profile("""
            {
              "packs": ["rise-office"],
              "sites": ["Moodle.School.Example", "login.microsoftonline.com"],
              "network": { "endpoints": [
                { "name": "license", "host": "20.30.40.50", "protocol": "tcp", "ports": [27000, 27001] }
              ] }
            }
            """);

        var compiled = EgressCompiler.Compile(ImageManifest(), profile);

        Assert.IsEmpty(compiled.Problems);
        var byHost = compiled.Rules.Application
            .SelectMany(rule => rule.TargetFqdns.Select(host => (Host: host, Rule: rule)))
            .ToDictionary(pair => pair.Host, pair => pair.Rule);
        Assert.IsTrue(byHost.ContainsKey("activation.sls.microsoft.com"));
        Assert.IsTrue(byHost.ContainsKey("moodle.school.example"));
        Assert.HasCount(1, byHost["login.microsoftonline.com"].Protocols);
        var license = compiled.Rules.Network.Single(rule => rule.DestinationAddresses.Contains("20.30.40.50"));
        CollectionAssert.AreEqual(new[] { 27000, 27001 }, license.Ports.ToArray());
    }

    [TestMethod]
    public void WhatBasicFirewallCannotEnforceOrRiseNeverOpensIsAProblem()
    {
        var profile = Profile("""
            {
              "sites": ["*.example.com", "8.8.8.8"],
              "network": { "endpoints": [
                { "name": "private", "host": "10.1.2.3", "protocol": "tcp", "ports": [443] },
                { "name": "range", "host": "20.0.0.0/8", "protocol": "udp", "ports": [500] },
                { "name": "by-name", "host": "license.example.com", "protocol": "tcp", "ports": [27000] },
                { "name": "rdp", "host": "20.30.40.50", "protocol": "tcp", "ports": [3389] },
                { "name": "wildcard", "host": "*.example.com", "protocol": "https", "ports": [443] },
                { "name": "ftp", "host": "files.example.com", "protocol": "ftp", "ports": [21] }
              ] }
            }
            """);

        var compiled = EgressCompiler.Compile(ImageManifest(), profile);

        Assert.HasCount(8, compiled.Problems);
        Assert.IsFalse(compiled.Rules.Application.Any(rule => rule.TargetFqdns.Contains("files.example.com")));
        Assert.IsFalse(compiled.Rules.Network.Any(rule => rule.DestinationAddresses.Contains("10.1.2.3")));
    }

    [TestMethod]
    [DataRow("10.0.0.1", "10.0.0.1", "10.0.0.1")]
    [DataRow("10.1.2.3/24", "10.1.2.0", "10.1.2.255")]
    [DataRow("0.0.0.0/0", "0.0.0.0", "255.255.255.255")]
    [DataRow("172.20.0.4-172.20.0.9", "172.20.0.4", "172.20.0.9")]
    public void AddressesPrefixesAndRangesParse(string text, string first, string last)
    {
        var range = Ipv4Range.Parse(text);

        Assert.AreEqual(Ipv4Range.Parse(first).First, range.First);
        Assert.AreEqual(Ipv4Range.Parse(last).Last, range.Last);
    }

    [TestMethod]
    [DataRow("1.2.3")]
    [DataRow("010.0.0.1")]
    [DataRow("1.2.3.256")]
    [DataRow("1.2.3.4/33")]
    [DataRow("1.2.3.9-1.2.3.4")]
    [DataRow("Internet")]
    [DataRow("*")]
    public void AnythingElseIsNotAnAddress(string text) =>
        Assert.IsFalse(Ipv4Range.TryParse(text, out _));

    [TestMethod]
    public void CoverageNeedsEveryAddress()
    {
        var range = Ipv4Range.Parse("10.0.0.0/24");

        Assert.IsTrue(range.IsCoveredBy(
            [Ipv4Range.Parse("10.0.0.128/25"), Ipv4Range.Parse("10.0.0.0/25")]));
        Assert.IsFalse(range.IsCoveredBy(
            [Ipv4Range.Parse("10.0.0.0/25"), Ipv4Range.Parse("10.0.0.129-10.0.0.255")]));
    }

    private static void AssertNames(EgressRules rules)
    {
        var names = rules.Application.Select(rule => rule.Name)
            .Concat(rules.Network.Select(rule => rule.Name))
            .ToList();
        Assert.AreEqual(names.Count, names.Distinct(StringComparer.OrdinalIgnoreCase).Count());
        Assert.IsTrue(names.All(name => name.Length <= 80
            && name.All(c => char.IsAsciiLetterOrDigit(c) || c is '_' or '.' or '-')));
    }

    private static EgressManifest ImageManifest()
    {
        using var document = JsonDocument.Parse(File.ReadAllText(
            Path.Combine(AppContext.BaseDirectory, "Egress", "2026.12.17.json")));
        return EgressCompiler.ParseManifest(document.RootElement);
    }

    private static EgressProfile Profile(string json)
    {
        using var document = JsonDocument.Parse(json);
        return EgressCompiler.ParseProfile(document.RootElement);
    }
}
