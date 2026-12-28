using System.Diagnostics;
using System.Net;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class AzureGuestGatewayTests
{
    private const string SubscriptionId = "00000000-0000-0000-0000-000000000001";

    private const string Secret = "secret-registration-token";

    private const string FirstStartFactsJson =
        """{"firstBoot":"success","entraJoined":true,"tenantId":"00000000-0000-0000-0000-000000000002","deviceId":"00000000-0000-0000-0000-000000000003","pendingReboot":false}""";

    private const string ProbeFactsJson =
        """{"ready":true,"imageVersion":"2026.12.9","windowsBuild":"26200.1234","profile":"wiskunde","reasons":[]}""";

    private static readonly DateTimeOffset Now =
        new(2026, 12, 28, 12, 0, 0, TimeSpan.Zero);

    private static readonly Seat Seat = Seat.Planned(
        "exam-one",
        1,
        SeatRole.Exam,
        new PoolKey(SubscriptionId, "westeurope", "1", "Standard_D4s_v5"));

    [TestMethod]
    public async Task StartAsync_SubmitsTheStarterWhenTheCommandIsMissing()
    {
        var handler = new QueueHandler(
            _ => Error(HttpStatusCode.NotFound, "ResourceNotFound"),
            _ => QueueHandler.Json(HttpStatusCode.Created, "{}"));

        var result = await Gateway(handler).StartAsync(
            new GuestStartRequest(Key(GuestStep.FirstStart)),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(GuestStartOutcome.Submitted, result.Value);
        Assert.AreEqual(HttpMethod.Get, handler.Requests[0].Method);
        Assert.AreEqual(HttpMethod.Put, handler.Requests[1].Method);
        Assert.AreEqual(CommandUri("first-start"), handler.Requests[1].Uri.AbsoluteUri);
        var body = JsonNode.Parse(handler.Requests[1].Body!)!;
        var properties = body["properties"]!;
        Assert.AreEqual("westeurope", (string?)body["location"]);
        Assert.IsTrue((bool?)properties["asyncExecution"]);
        StringAssert.Contains((string?)properties["source"]!["script"], "RISE-START first-start");
        Assert.AreEqual(1800, (int?)properties["timeoutInSeconds"]);
        Assert.AreEqual("""[{"name":"WaitSeconds","value":"1500"}]""", properties["parameters"]!.ToJsonString());
        Assert.AreEqual("[]", properties["protectedParameters"]!.ToJsonString());
        CollectionAssert.AreEquivalent(
            new[] { GovernorCallKind.ArmRead, GovernorCallKind.ArmWrite, GovernorCallKind.ComputeUpdateVm },
            result.CallCosts.Select(cost => cost.Kind).ToArray());
    }

    [TestMethod]
    public async Task StartAsync_SendsTheTokenOnlyAsProtectedParameter()
    {
        var handler = new QueueHandler(
            _ => Error(HttpStatusCode.NotFound, "ResourceNotFound"),
            _ => QueueHandler.Json(HttpStatusCode.OK, "{}"));

        var result = await Gateway(handler).StartAsync(
            new GuestStartRequest(
                Key(GuestStep.Register),
                RegistrationToken: new AvdRegistrationToken(Secret, Now.AddHours(1))),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        var put = handler.Requests[1].Body!;
        var properties = JsonNode.Parse(put)!["properties"]!;
        Assert.AreEqual(1500, (int?)properties["timeoutInSeconds"]);
        Assert.AreEqual(
            """[{"name":"EnforcementWaitSeconds","value":"300"}]""",
            properties["parameters"]!.ToJsonString());
        Assert.AreEqual(
            $$"""[{"name":"RegistrationToken","value":"{{Secret}}"}]""",
            properties["protectedParameters"]!.ToJsonString());
        Assert.AreEqual(put.IndexOf(Secret, StringComparison.Ordinal), put.LastIndexOf(Secret, StringComparison.Ordinal));
        Assert.DoesNotContain(Secret, handler.Requests[1].Uri.AbsoluteUri);
    }

    [TestMethod]
    public async Task StartAsync_KeepsAnExistingCommand()
    {
        var handler = new QueueHandler(_ => Command("Running", string.Empty));

        var result = await Gateway(handler).StartAsync(
            new GuestStartRequest(Key(GuestStep.Probe)),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(GuestStartOutcome.AlreadyExists, result.Value);
        Assert.HasCount(1, handler.Requests);
    }

    [TestMethod]
    public async Task StartAsync_FailsWhenTheVmIsNotThere()
    {
        var handler = new QueueHandler(
            _ => Error(HttpStatusCode.NotFound, "ParentResourceNotFound"),
            _ => Error(HttpStatusCode.NotFound, "ParentResourceNotFound"));

        var result = await Gateway(handler).StartAsync(
            new GuestStartRequest(Key(GuestStep.FirstStart)),
            CancellationToken.None);

        Assert.IsFalse(result.Succeeded);
        Assert.AreEqual(404, result.HttpStatus);
        Assert.AreEqual("ParentResourceNotFound", result.AzureErrorCode);
    }

    [TestMethod]
    public async Task StartAsync_RefusesAnExpiredTokenWithoutCallingAzure()
    {
        var handler = new QueueHandler();

        var result = await Gateway(handler).StartAsync(
            new GuestStartRequest(
                Key(GuestStep.Register),
                RegistrationToken: new AvdRegistrationToken(Secret, Now)),
            CancellationToken.None);

        Assert.IsFalse(result.Succeeded);
        Assert.AreEqual("RegistrationTokenExpired", result.AzureErrorCode);
        Assert.IsEmpty(handler.Requests);
    }

    [TestMethod]
    [DataRow(GuestStep.Register, false, 0)]
    [DataRow(GuestStep.FirstStart, true, 0)]
    [DataRow(GuestStep.Enforcement, false, 61)]
    public async Task StartAsync_RejectsAWrongTokenOrWait(GuestStep step, bool withToken, int waitMinutes)
    {
        var request = new GuestStartRequest(
            Key(step),
            waitMinutes == 0 ? null : TimeSpan.FromMinutes(waitMinutes),
            withToken ? new AvdRegistrationToken(Secret, Now.AddHours(1)) : null);

        await Assert.ThrowsExactlyAsync<ArgumentException>(
            () => Gateway(new QueueHandler()).StartAsync(request, CancellationToken.None));
    }

    [TestMethod]
    [DataRow("Running", "Succeeded", "RISE-START probe", GuestReadState.Running)]
    [DataRow("Pending", "Updating", "", GuestReadState.Running)]
    [DataRow("", "Creating", "", GuestReadState.Running)]
    [DataRow("", "Failed", "", GuestReadState.NeverStarted)]
    [DataRow("Failed", "Succeeded", "", GuestReadState.NeverStarted)]
    [DataRow("TimedOut", "Succeeded", "RISE-START probe", GuestReadState.NoReport)]
    [DataRow("Succeeded", "Succeeded", "RISE-START probe\nRISE-REPORT {\"schema\":1", GuestReadState.InvalidReport)]
    public async Task ReadAsync_ClassifiesACommandWithoutAValidReport(
        string executionState,
        string provisioningState,
        string output,
        GuestReadState expected)
    {
        var handler = new QueueHandler(_ => Command(executionState, output, provisioningState));

        var result = await Gateway(handler).ReadAsync(Key(GuestStep.Probe), CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(expected, result.Value!.State);
        Assert.IsNull(result.Value.Report);
        Assert.AreEqual($"{CommandUri("probe")}&$expand=instanceView", handler.Requests[0].Uri.AbsoluteUri);
    }

    [TestMethod]
    public async Task ReadAsync_ReportsAMissingCommand()
    {
        var handler = new QueueHandler(_ => Error(HttpStatusCode.NotFound, "ResourceNotFound"));

        var result = await Gateway(handler).ReadAsync(Key(GuestStep.Probe), CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(GuestReadState.NotFound, result.Value!.State);
    }

    [TestMethod]
    public async Task ReadAsync_ReadsTheReportOfEveryStep()
    {
        var first = await ReadReport(GuestStep.FirstStart, Report("first-start", FirstStartFactsJson));
        var enforcement = await ReadReport(
            GuestStep.Enforcement,
            Report(
                "enforcement",
                """{"proof":"pending","blockedAfterSeconds":null,"repairedBy":null}""",
                status: "pending",
                exitCode: 3,
                reason: "applocker-proof-pending"));
        var register = await ReadReport(
            GuestStep.Register,
            Report("register", """{"registered":true}"""));
        var probe = await ReadReport(GuestStep.Probe, Report("probe", ProbeFactsJson, bootTime: "null"));

        Assert.AreEqual(
            new FirstStartFacts(
                "success",
                true,
                "00000000-0000-0000-0000-000000000002",
                "00000000-0000-0000-0000-000000000003",
                false),
            first.Facts);
        Assert.AreEqual(new DateTimeOffset(2026, 12, 28, 11, 40, 0, TimeSpan.FromHours(1)), first.BootTime);
        Assert.AreEqual(GuestStepStatus.Pending, enforcement.Status);
        Assert.AreEqual(3, enforcement.ExitCode);
        Assert.AreEqual("applocker-proof-pending", enforcement.Reason);
        Assert.AreEqual(new EnforcementFacts("pending", null, null), enforcement.Facts);
        Assert.AreEqual(new RegisterFacts(true), register.Facts);
        var probeFacts = (ProbeFacts)probe.Facts;
        Assert.IsTrue(probeFacts.Ready);
        Assert.AreEqual("wiskunde", probeFacts.Profile);
        Assert.IsEmpty(probeFacts.Reasons);
        Assert.IsNull(probe.BootTime);
    }

    [TestMethod]
    [DataRow("\"schema\":1", "\"schema\":2")]
    [DataRow("\"schema\":1", "\"schema\":1,\"note\":\"free text\"")]
    [DataRow("\"step\":\"probe\"", "\"step\":\"register\"")]
    [DataRow("\"exitCode\":0", "\"exitCode\":1")]
    [DataRow("\"reason\":\"\"", "\"reason\":\"Not A Code\"")]
    [DataRow("\"bootTime\":null", "\"bootTime\":\"yesterday\"")]
    [DataRow("\"ready\":true", "\"ready\":false")]
    [DataRow("\"reasons\":[]", "\"reasons\":[],\"secret\":\"x\"")]
    [DataRow("\"reasons\":[]", "\"reasons\":[\"Not A Code\"]")]
    public async Task ReadAsync_RejectsAReportThatDoesNotFit(string find, string replace)
    {
        var report = Report("probe", ProbeFactsJson, bootTime: "null");
        Assert.Contains(find, report);
        var handler = new QueueHandler(
            _ => Command("Succeeded", "RISE-START probe\n" + report.Replace(find, replace, StringComparison.Ordinal)));

        var result = await Gateway(handler).ReadAsync(Key(GuestStep.Probe), CancellationToken.None);

        Assert.AreEqual(GuestReadState.InvalidReport, result.Value!.State);
        Assert.IsNull(result.Value.Report);
    }

    [TestMethod]
    public async Task ReadAsync_RejectsAReportThatIsTooLargeAndReadsMessageArrays()
    {
        var report = Report("probe", ProbeFactsJson);
        var large = report.Replace("\"schema\"", new string(' ', 3_500) + "\"schema\"", StringComparison.Ordinal);
        var array = new JsonObject
        {
            ["properties"] = new JsonObject
            {
                ["provisioningState"] = "Succeeded",
                ["instanceView"] = new JsonObject
                {
                    ["executionState"] = "Running",
                    ["output"] = new JsonArray(new JsonObject { ["message"] = report }),
                },
            },
        };
        var handler = new QueueHandler(
            _ => Command("Succeeded", large),
            _ => Ok(array));
        var gateway = Gateway(handler);

        var tooLarge = await gateway.ReadAsync(Key(GuestStep.Probe), CancellationToken.None);
        var listed = await gateway.ReadAsync(Key(GuestStep.Probe), CancellationToken.None);

        Assert.AreEqual(GuestReadState.InvalidReport, tooLarge.Value!.State);
        Assert.AreEqual(GuestReadState.Reported, listed.Value!.State);
        Assert.AreEqual("Running", listed.Value.ExecutionState);
    }

    [TestMethod]
    [OSCondition(OperatingSystems.Windows)]
    [DataRow(GuestStep.FirstStart, "", GuestStepStatus.Pending, 3, "first-start-missing")]
    [DataRow(GuestStep.FirstStart, """{"result":"failed","failure":"entra-join-timeout"}""", GuestStepStatus.Failed, 1, "entra-join-timeout")]
    [DataRow(GuestStep.FirstStart, """{"result":"success","pendingReboot":false}""", GuestStepStatus.Ok, 0, "")]
    [DataRow(GuestStep.Enforcement, "", GuestStepStatus.Pending, 3, "applocker-proof-pending")]
    [DataRow(GuestStep.Enforcement, """{"phase":"boot","state":"blocked","bootTime":"@BOOT@","blockedAfterSeconds":45}""", GuestStepStatus.Ok, 0, "")]
    [DataRow(GuestStep.Enforcement, """{"phase":"boot","state":"never","bootTime":"@BOOT@"}""", GuestStepStatus.Failed, 1, "applocker-not-enforcing")]
    [DataRow(GuestStep.Register, "param([string] $RegistrationToken, [string] $Root, [switch] $Apply)\nexit 0", GuestStepStatus.Ok, 0, "")]
    [DataRow(GuestStep.Register, "param([string] $RegistrationToken, [string] $Root, [int] $EnforcementWaitSeconds, [switch] $Apply)\nif ($EnforcementWaitSeconds -ne 300) { exit 2 }\nexit 0", GuestStepStatus.Ok, 0, "")]
    [DataRow(GuestStep.Register, "param([string] $RegistrationToken, [string] $Root, [switch] $Apply)\nWrite-Output 'FOUT: msi-logging-policy: uitleg'\nexit 1", GuestStepStatus.Failed, 1, "msi-logging-policy")]
    [DataRow(GuestStep.Probe, ProbeFactsJson, GuestStepStatus.Ok, 0, "")]
    [DataRow(GuestStep.Probe, """{"ready":false,"reasons":["reboot-pending"]}""", GuestStepStatus.Pending, 3, "reboot-pending")]
    public async Task Starter_ReportsWhatTheReaderAccepts(
        GuestStep step,
        string fixture,
        GuestStepStatus status,
        int exitCode,
        string reason)
    {
        var report = await RunStarter(step, fixture);

        Assert.AreEqual(status, report.Status);
        Assert.AreEqual(exitCode, report.ExitCode);
        Assert.AreEqual(reason, report.Reason);
        Assert.IsNotNull(report.BootTime);
    }

    [TestMethod]
    [OSCondition(OperatingSystems.Windows)]
    [DataRow("@BOOT@", true)]
    [DataRow("2000-01-01T00:00:00Z", false)]
    public async Task Starter_SeesWhetherTheRestartAfterTheFirstStartIsStillDue(string bootTime, bool pendingReboot)
    {
        var report = await RunStarter(
            GuestStep.FirstStart,
            $$"""{"result":"success","pendingReboot":true,"bootTime":"{{bootTime}}"}""");

        Assert.AreEqual(pendingReboot, ((FirstStartFacts)report.Facts).PendingReboot);
    }

    [TestMethod]
    [DataRow(HttpStatusCode.OK, true)]
    [DataRow(HttpStatusCode.Accepted, true)]
    [DataRow(HttpStatusCode.NoContent, true)]
    [DataRow(HttpStatusCode.NotFound, true)]
    [DataRow(HttpStatusCode.Conflict, false)]
    public async Task RemoveAsync_SucceedsWhenTheCommandIsGone(HttpStatusCode status, bool succeeded)
    {
        var handler = new QueueHandler(_ => QueueHandler.Json(status, string.Empty));

        var result = await Gateway(handler).RemoveAsync(Key(GuestStep.Register), CancellationToken.None);

        Assert.AreEqual(succeeded, result.Succeeded);
        Assert.AreEqual(HttpMethod.Delete, handler.Requests[0].Method);
        Assert.AreEqual(CommandUri("register"), handler.Requests[0].Uri.AbsoluteUri);
    }

    private static async Task<GuestReport> ReadReport(GuestStep step, string report)
    {
        var handler = new QueueHandler(_ => Command("Succeeded", "RISE-START x\n" + report));

        var result = await Gateway(handler).ReadAsync(Key(step), CancellationToken.None);

        Assert.AreEqual(GuestReadState.Reported, result.Value!.State);
        return result.Value.Report!;
    }

    // Runs the starter in Windows PowerShell in Constrained Language Mode, as under the allow list of the image,
    // and reads its output with the gateway. The fixture is the file on the VM that the starter reads or starts.
    private static async Task<GuestReport> RunStarter(GuestStep step, string fixture)
    {
        var (script, file) = step switch
        {
            GuestStep.FirstStart => ("wait-first-start", @"state\first-boot.json"),
            GuestStep.Enforcement => ("wait-enforcement", @"state\enforcement.json"),
            GuestStep.Register => ("start-register", @"bin\register-host.ps1"),
            _ => ("run-probe", "probe.ps1"),
        };
        var root = Directory.CreateTempSubdirectory("rise-guest-").FullName;
        try
        {
            var path = Path.Combine(root, script + ".ps1");
            await using (var resource = typeof(AzureGuestGateway).Assembly
                .GetManifestResourceStream($"Rise.Azure.Guest.{script}.ps1")!)
            await using (var target = File.Create(path))
            {
                await resource.CopyToAsync(target);
            }

            Assert.IsTrue((await File.ReadAllTextAsync(path)).All(char.IsAscii));
            if (fixture.Length > 0)
            {
                var content = step == GuestStep.Probe
                    ? $"param([string] $Root)\nWrite-Output '{fixture}'\n"
                    : fixture;
                Directory.CreateDirectory(Path.GetDirectoryName(Path.Combine(root, file))!);
                await File.WriteAllTextAsync(Path.Combine(root, file), content);
            }

            var harness = Path.Combine(root, "harness.ps1");
            await File.WriteAllTextAsync(harness, StarterHarness);
            var start = new ProcessStartInfo("powershell.exe")
            {
                RedirectStandardError = true,
                RedirectStandardOutput = true,
                UseShellExecute = false,
            };
            foreach (var argument in new[]
            {
                "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", harness,
                "-Script", path, "-RiseRoot", root, "-Step", step.ToString(), "-Token", Secret,
            })
            {
                start.ArgumentList.Add(argument);
            }

            using var process = Process.Start(start)!;
            var errors = process.StandardError.ReadToEndAsync();
            var output = await process.StandardOutput.ReadToEndAsync();
            await process.WaitForExitAsync();

            Assert.Contains("exit=0", output, await errors);
            Assert.DoesNotContain("LINT:", output);
            Assert.DoesNotContain(Secret, output + await errors);
            return await ReadReport(step, output);
        }
        finally
        {
            Directory.Delete(root, recursive: true);
        }
    }

    // Refuses method calls and static members on every path, then fakes the join state and runs the starter.
    private const string StarterHarness = """
        param([string] $Script, [string] $RiseRoot, [string] $Step, [string] $Token)
        $ErrorActionPreference = 'Stop'
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref] $null, [ref] $errors)
        if ($errors) { 'LINT: parse errors' }
        $refused = $ast.FindAll({
                param($node)
                if ($node -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) { return $true }
                if ($node -is [System.Management.Automation.Language.MemberExpressionAst]) { return $node.Static }
                if ($node -is [System.Management.Automation.Language.CommandAst]) {
                    return @('Add-Type', 'New-Object', 'Invoke-Expression', 'Invoke-Command') -contains $node.GetCommandName()
                }
                if ($node -is [System.Management.Automation.Language.TypeExpressionAst]) {
                    $parent = $node.Parent
                    return -not ($parent -is [System.Management.Automation.Language.BinaryExpressionAst] -and
                        @('Is', 'IsNot') -contains [string] $parent.Operator)
                }
                return $false
            }, $true)
        foreach ($node in $refused) { 'LINT: ' + $node.Extent.Text }

        function dsregcmd.exe {
            ' AzureAdJoined : YES'
            ' TenantId : 00000000-0000-0000-0000-000000000002'
            ' DeviceId : 00000000-0000-0000-0000-000000000003'
        }
        $boot = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        foreach ($state in @(Get-ChildItem -Path (Join-Path $RiseRoot 'state\*.json') -ErrorAction SilentlyContinue)) {
            (Get-Content -LiteralPath $state.FullName -Raw).Replace('@BOOT@', $boot) | Set-Content -LiteralPath $state.FullName
        }
        $arguments = @{ RiseRoot = $RiseRoot }
        if ($Step -eq 'FirstStart' -or $Step -eq 'Enforcement') { $arguments['WaitSeconds'] = 0 }
        if ($Step -eq 'Register') { $arguments['RegistrationToken'] = $Token }

        $ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'
        & $Script @arguments
        'exit=' + $LASTEXITCODE
        """;

    private static string Report(
        string step,
        string facts,
        string status = "ok",
        int exitCode = 0,
        string reason = "",
        string bootTime = "\"2026-12-28T11:40:00+01:00\"") =>
        $"RISE-REPORT {{\"schema\":1,\"step\":\"{step}\",\"status\":\"{status}\",\"exitCode\":{exitCode},\"reason\":\"{reason}\",\"bootTime\":{bootTime},\"facts\":{facts}}}";

    private static GuestStepRequest Key(GuestStep step) => new("exam-one", Seat, step, 0);

    private static string CommandUri(string slug) =>
        $"https://management.azure.com/subscriptions/{SubscriptionId}/resourceGroups/rg-exam/providers/Microsoft.Compute/virtualMachines/{Seat.Resources.VmName}/runCommands/rise-{slug}-a1-b0-c1?api-version=2026-04-01";

    private static AzureGuestGateway Gateway(QueueHandler handler) =>
        new(
            new ArmHttpClient(new FakeCredential(), handler),
            [
                new AzureDeploymentScope(
                    SubscriptionId,
                    "westeurope",
                    "rg-exam",
                    $"/subscriptions/{SubscriptionId}/resourceGroups/rg-net/providers/Microsoft.Network/virtualNetworks/vnet-exam/subnets/exam",
                    "exam-one",
                    "2026-12-31",
                    "rise-tests"),
            ],
            new FixedTimeProvider());

    private static HttpResponseMessage Command(
        string executionState,
        string output,
        string provisioningState = "Succeeded")
    {
        var instanceView = new JsonObject { ["output"] = output };
        if (executionState.Length > 0)
        {
            instanceView["executionState"] = executionState;
        }

        return Ok(new JsonObject
        {
            ["properties"] = new JsonObject
            {
                ["provisioningState"] = provisioningState,
                ["instanceView"] = instanceView,
            },
        });
    }

    private static HttpResponseMessage Ok(JsonObject body) =>
        QueueHandler.Json(HttpStatusCode.OK, body.ToJsonString());

    private static HttpResponseMessage Error(HttpStatusCode status, string code) =>
        QueueHandler.Json(status, $$$"""{"error":{"code":"{{{code}}}","message":"x"}}""");

    private sealed class FixedTimeProvider : TimeProvider
    {
        public override DateTimeOffset GetUtcNow() => Now;
    }
}
