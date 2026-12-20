using Rise.Plan;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using System.Text.Json;

namespace Rise.Core.Tests;

[TestClass]
public sealed class PlanCliSampleTests
{
    [TestMethod]
    [DataRow("1000-two-regions", false)]
    [DataRow("100-places", true)]
    [DataRow("5000-places", false)]
    [DataRow("blocked-pool", false)]
    [DataRow("below-target", false)]
    public void RisePlan_JsonOutput_EqualsExpectedFile(
        string scenario,
        bool includeStats)
    {
        var directory = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            scenario);
        var arguments = new List<string>
        {
            "--exam",
            Path.Combine(directory, "exam.json"),
            "--pools",
            Path.Combine(directory, "pools.json"),
        };
        if (includeStats)
        {
            arguments.Add("--stats");
            arguments.Add(Path.Combine(directory, "stats.json"));
        }

        arguments.Add("--params");
        arguments.Add(Path.Combine(directory, "params.json"));
        arguments.Add("--format");
        arguments.Add("json");
        var output = new StringWriter { NewLine = "\n" };
        var error = new StringWriter { NewLine = "\n" };

        var exitCode = RisePlanApplication.Run(
            arguments.ToArray(),
            output,
            error);

        Assert.AreEqual(0, exitCode, error.ToString());
        Assert.AreEqual(
            File.ReadAllText(
                Path.Combine(directory, "expected.json")),
            output.ToString());
    }

    [TestMethod]
    public void RisePlan_InvalidArguments_ReturnsNonZeroWithoutStackTrace()
    {
        var output = new StringWriter();
        var error = new StringWriter();

        var exitCode = RisePlanApplication.Run(
            ["--format", "xml"],
            output,
            error);

        Assert.AreNotEqual(0, exitCode);
        Assert.AreEqual(string.Empty, output.ToString());
        StringAssert.Contains(error.ToString(), "Fout in invoer");
        Assert.IsFalse(error.ToString().Contains("StackTrace"));
        Assert.IsFalse(error.ToString().Contains("   at "));
    }

    [TestMethod]
    public void RisePlan_UnknownPoolField_IsRejectedWithFieldName()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var invalid = Path.Combine(
            AppContext.BaseDirectory,
            "invalid-unknown-pool.json");
        try
        {
            File.WriteAllText(
                invalid,
                File.ReadAllText(Path.Combine(sample, "pools.json"))
                    .Replace(
                        "\"restricted\": false",
                        "\"restriced\": false",
                        StringComparison.Ordinal));

            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    invalid,
                    "--params",
                    Path.Combine(sample, "params.json"),
                ],
                output,
                error);

            Assert.AreNotEqual(0, exitCode);
            StringAssert.Contains(error.ToString(), "restriced");
            Assert.AreEqual(string.Empty, output.ToString());
            Assert.IsFalse(error.ToString().Contains("   at "));
        }
        finally
        {
            File.Delete(invalid);
        }
    }

    [TestMethod]
    public void RisePlan_MissingK1Boolean_IsRejected()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var invalid = Path.Combine(
            AppContext.BaseDirectory,
            "invalid-missing-boolean.json");
        try
        {
            var text = File.ReadAllText(
                Path.Combine(sample, "pools.json"));
            File.WriteAllText(
                invalid,
                text.Replace(
                    "\"hasEntitlement\": true,",
                    string.Empty,
                    StringComparison.Ordinal));

            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    invalid,
                    "--params",
                    Path.Combine(sample, "params.json"),
                ],
                output,
                error);

            Assert.AreNotEqual(0, exitCode);
            StringAssert.Contains(error.ToString(), "hasEntitlement");
            Assert.AreEqual(string.Empty, output.ToString());
        }
        finally
        {
            File.Delete(invalid);
        }
    }

    [TestMethod]
    public void RisePlan_NullSeatGroup_IsAFieldError()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var invalid = Path.Combine(
            AppContext.BaseDirectory,
            "invalid-null-seat-group.json");
        try
        {
            var text = File.ReadAllText(
                Path.Combine(sample, "exam.json"));
            var start = text.IndexOf(
                "  \"seatGroups\": [",
                StringComparison.Ordinal);
            var end = text.IndexOf(
                "\n  ]",
                start,
                StringComparison.Ordinal);
            Assert.IsGreaterThanOrEqualTo(0, start);
            Assert.IsGreaterThanOrEqualTo(0, end);
            text = string.Concat(
                text.AsSpan(0, start),
                "  \"seatGroups\": [ null ]\n",
                text.AsSpan(end + 4));
            File.WriteAllText(invalid, text);

            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    invalid,
                    "--pools",
                    Path.Combine(sample, "pools.json"),
                    "--params",
                    Path.Combine(sample, "params.json"),
                ],
                output,
                error);

            Assert.AreNotEqual(0, exitCode);
            StringAssert.Contains(error.ToString(), "seatGroups[0]");
            Assert.IsFalse(error.ToString().Contains("NullReferenceException"));
            Assert.IsFalse(error.ToString().Contains("   at "));
        }
        finally
        {
            File.Delete(invalid);
        }
    }

    [TestMethod]
    public void RisePlan_ExactDecimalShareIsNotRoundedUp()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "100-places");
        var parameters = Path.Combine(
            AppContext.BaseDirectory,
            "params-exact-share.json");
        try
        {
            File.WriteAllText(
                parameters,
                File.ReadAllText(Path.Combine(sample, "params.json"))
                    .Replace(
                        "\"maxPoolShare\": 0.5",
                        "\"maxPoolShare\": 0.49999999999999994",
                        StringComparison.Ordinal));
            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    Path.Combine(sample, "pools.json"),
                    "--stats",
                    Path.Combine(sample, "stats.json"),
                    "--params",
                    parameters,
                    "--format",
                    "json",
                ],
                output,
                error);

            Assert.AreEqual(0, exitCode, error.ToString());
            Assert.IsTrue(
                JsonDocument.Parse(output.ToString())
                    .RootElement
                    .GetProperty("unassignedPlaces")
                    .GetInt64() == 2);
        }
        finally
        {
            File.Delete(parameters);
        }
    }

    [TestMethod]
    public void RisePlan_RejectsProbeWeightOneWithoutSensitivity()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var parameters = Path.Combine(
            AppContext.BaseDirectory,
            "params-sensitivity.json");
        try
        {
            File.WriteAllText(
                parameters,
                """
                {
                  "l99Seconds": 900,
                  "buffer": {
                    "probeWeight": 1.0
                  }
                }
                """);
            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    Path.Combine(sample, "pools.json"),
                    "--params",
                    parameters,
                ],
                output,
                error);

            Assert.AreNotEqual(0, exitCode);
            StringAssert.Contains(error.ToString(), "sensitivity");
            Assert.AreEqual(string.Empty, output.ToString());
        }
        finally
        {
            File.Delete(parameters);
        }
    }

    [TestMethod]
    public void RisePlan_AllowsProbeWeightOneWithSensitivityFlag()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var parameters = Path.Combine(
            AppContext.BaseDirectory,
            "params-sensitivity.json");
        try
        {
            File.WriteAllText(
                parameters,
                """
                {
                  "l99Seconds": 900,
                  "buffer": {
                    "probeWeight": 1.0
                  }
                }
                """);
            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--sensitivity",
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    Path.Combine(sample, "pools.json"),
                    "--params",
                    parameters,
                    "--format",
                    "json",
                ],
                output,
                error);

            Assert.AreEqual(0, exitCode, error.ToString());
            using var document = JsonDocument.Parse(output.ToString());
            Assert.IsTrue(document.RootElement
                .GetProperty("parameters")
                .GetProperty("buffer")
                .GetProperty("sensitivityMode")
                .GetBoolean());
        }
        finally
        {
            File.Delete(parameters);
        }
    }

    [TestMethod]
    [DataRow("1000-two-regions", false, 89)]
    [DataRow("5000-places", false, 423)]
    public void RisePlan_NoDataStartUsesSameCohortGrouping(
        string scenario,
        bool includeStats,
        long expectedStart)
    {
        var directory = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            scenario);
        var arguments = new List<string>
        {
            "--exam",
            Path.Combine(directory, "exam.json"),
            "--pools",
            Path.Combine(directory, "pools.json"),
        };
        if (includeStats)
        {
            arguments.Add("--stats");
            arguments.Add(Path.Combine(directory, "stats.json"));
        }

        arguments.Add("--params");
        arguments.Add(Path.Combine(directory, "params.json"));
        arguments.Add("--format");
        arguments.Add("json");
        var output = new StringWriter();
        var error = new StringWriter();

        var exitCode = RisePlanApplication.Run(
            arguments.ToArray(),
            output,
            error);

        Assert.AreEqual(0, exitCode, error.ToString());
        using var document = JsonDocument.Parse(output.ToString());
        Assert.AreEqual(
            expectedStart,
            document.RootElement
                .GetProperty("buffer")
                .GetProperty("startExtraVms")
                .GetInt64());
    }

    [TestMethod]
    public void RisePlan_UsesDutchNumbersAndBatchTerminology()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var output = new StringWriter();
        var error = new StringWriter();

        var exitCode = RisePlanApplication.Run(
            [
                "--exam",
                Path.Combine(sample, "exam.json"),
                "--pools",
                Path.Combine(sample, "pools.json"),
                "--params",
                Path.Combine(sample, "params.json"),
                "--explain",
            ],
            output,
            error);

        Assert.AreEqual(0, exitCode, error.ToString());
        var text = output.ToString();
        StringAssert.Contains(text, "1.000 plekken");
        StringAssert.Contains(text, "doelkans");
        StringAssert.Contains(text, "99,");
        StringAssert.Contains(text, " %");
        StringAssert.Contains(text, "Batches");
        Assert.IsFalse(text.Contains("Tranches"));
        Assert.IsFalse(text.Contains("tranche "));
        Assert.IsFalse(text.Contains("verlopen"));
        StringAssert.Contains(
            text,
            "00000000-0000-0000-0000-000000000102");
    }

    [TestMethod]
    public void RisePlan_AcceptsLegacyCohortLevelAlias()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var parameters = Path.Combine(
            AppContext.BaseDirectory,
            "params-legacy-cohort.json");
        try
        {
            File.WriteAllText(
                parameters,
                File.ReadAllText(Path.Combine(sample, "params.json"))
                    .Replace(
                        "\"cohortGranularity\": \"regionSize\"",
                        "\"cohortKeyLevel\": \"regionVmSizeBatch\"",
                        StringComparison.Ordinal));
            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    Path.Combine(sample, "pools.json"),
                    "--params",
                    parameters,
                    "--format",
                    "json",
                ],
                output,
                error);

            Assert.AreEqual(0, exitCode, error.ToString());
            using var document = JsonDocument.Parse(output.ToString());
            Assert.AreEqual(
                "regionSize",
                document.RootElement
                    .GetProperty("parameters")
                    .GetProperty("cohortGranularity")
                    .GetString());
        }
        finally
        {
            File.Delete(parameters);
        }
    }

    [TestMethod]
    public void RisePlan_ReadsNamedBatchSizeClassAndUtcDay()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "100-places");
        var statistics = Path.Combine(
            AppContext.BaseDirectory,
            "stats-named-class.json");
        try
        {
            File.WriteAllText(
                statistics,
                File.ReadAllText(Path.Combine(sample, "stats.json"))
                    .Replace(
                        "\"batchSizeClass\": 25",
                        "\"batchSizeClass\": \"26-100\"",
                        StringComparison.Ordinal));
            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    Path.Combine(sample, "pools.json"),
                    "--stats",
                    statistics,
                    "--params",
                    Path.Combine(sample, "params.json"),
                    "--format",
                    "json",
                ],
                output,
                error);

            Assert.AreEqual(0, exitCode, error.ToString());
            Assert.AreEqual(
                300,
                JsonDocument.Parse(output.ToString())
                    .RootElement
                    .GetProperty("pools")[0]
                    .GetProperty("evidence")
                    .GetProperty("firstAttempts")
                    .GetInt64());
        }
        finally
        {
            File.Delete(statistics);
        }
    }

    [TestMethod]
    public void RisePlan_SensitivityDoesNotOverrideExamFixedPolicy()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var exam = Path.Combine(
            AppContext.BaseDirectory,
            "exam-sensitivity.json");
        try
        {
            var text = File.ReadAllText(Path.Combine(sample, "exam.json"));
            text = text.Replace(
                "\n  \"seatGroups\": [",
                "\n  \"buffer\": {\n"
                + "    \"mode\": \"fixedPercentage\",\n"
                + "    \"startBasisPoints\": 300,\n"
                + "    \"probeWeight\": 1.0\n"
                + "  },\n"
                + "  \"seatGroups\": [",
                StringComparison.Ordinal);
            File.WriteAllText(exam, text);

            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--sensitivity",
                    "--exam",
                    exam,
                    "--pools",
                    Path.Combine(sample, "pools.json"),
                    "--format",
                    "json",
                ],
                output,
                error);

            Assert.AreEqual(0, exitCode, error.ToString());
            using var document = JsonDocument.Parse(output.ToString());
            Assert.AreEqual(
                30,
                document.RootElement
                    .GetProperty("buffer")
                    .GetProperty("extraVms")
                    .GetInt64());
            Assert.AreEqual(
                "fixedPercentage",
                document.RootElement
                    .GetProperty("specification")
                    .GetProperty("buffer")
                    .GetProperty("mode")
                    .GetString());
        }
        finally
        {
            File.Delete(exam);
        }
    }

    [TestMethod]
    public void RisePlan_RejectsDuplicateJsonPropertyCaseInsensitively()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var invalid = Path.Combine(
            AppContext.BaseDirectory,
            "invalid-duplicate-property.json");
        try
        {
            File.WriteAllText(
                invalid,
                File.ReadAllText(Path.Combine(sample, "pools.json"))
                    .Replace(
                        "\"restricted\": false,",
                        "\"restricted\": true,\n      \"Restricted\": false,",
                        StringComparison.Ordinal));
            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    invalid,
                ],
                output,
                error);

            Assert.AreNotEqual(0, exitCode);
            StringAssert.Contains(error.ToString(), "Restricted");
            StringAssert.Contains(error.ToString(), "meer dan één keer");
        }
        finally
        {
            File.Delete(invalid);
        }
    }

    [TestMethod]
    public void RisePlan_FixedExtraVmCountIgnoresAdaptiveFloor()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var parameters = Path.Combine(
            AppContext.BaseDirectory,
            "params-fixed-count.json");
        try
        {
            File.WriteAllText(
                parameters,
                """
                {
                  "l99Seconds": 900,
                  "planningTimeUtc": "2034-12-01T00:00:00+00:00",
                  "buffer": {
                    "mode": "fixedPercentage",
                    "fixedExtraVms": 0,
                    "floorBasisPoints": 200
                  }
                }
                """);
            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    Path.Combine(sample, "pools.json"),
                    "--params",
                    parameters,
                    "--format",
                    "json",
                ],
                output,
                error);

            Assert.AreEqual(0, exitCode, error.ToString());
            using var document = JsonDocument.Parse(output.ToString());
            Assert.AreEqual(
                0,
                document.RootElement
                    .GetProperty("buffer")
                    .GetProperty("extraVms")
                    .GetInt64());
        }
        finally
        {
            File.Delete(parameters);
        }
    }

    [TestMethod]
    public void RisePlan_ReadsPreferredPoolList()
    {
        var sample = Path.Combine(
            AppContext.BaseDirectory,
            "Samples",
            "1000-two-regions");
        var parameters = Path.Combine(
            AppContext.BaseDirectory,
            "params-preferred.json");
        try
        {
            var text = File.ReadAllText(
                Path.Combine(sample, "params.json"));
            File.WriteAllText(
                parameters,
                text.Replace(
                    "\n  \"l99Seconds\": 900,",
                    "\n  \"preferredPools\": [\n"
                    + "    \"00000000-0000-0000-0000-000000000102\",\n"
                    + "    \"00000000-0000-0000-0000-000000000101\"\n"
                    + "  ],\n"
                    + "  \"l99Seconds\": 900,",
                    StringComparison.Ordinal));
            var output = new StringWriter();
            var error = new StringWriter();
            var exitCode = RisePlanApplication.Run(
                [
                    "--exam",
                    Path.Combine(sample, "exam.json"),
                    "--pools",
                    Path.Combine(sample, "pools.json"),
                    "--params",
                    parameters,
                    "--format",
                    "json",
                ],
                output,
                error);

            Assert.AreEqual(0, exitCode, error.ToString());
            using var document = JsonDocument.Parse(output.ToString());
            var preferred = document.RootElement
                .GetProperty("parameters")
                .GetProperty("preferredPools");
            Assert.AreEqual(
                "00000000-0000-0000-0000-000000000102",
                preferred[0].GetString());
        }
        finally
        {
            File.Delete(parameters);
        }
    }
}
