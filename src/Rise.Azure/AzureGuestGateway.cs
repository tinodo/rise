using System.Globalization;
using System.Net;
using System.Text;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

/// <summary>
/// Voert de gaststappen uit als managed Run Command op de examen-VM, met de dunne
/// starters uit de map Guest. Herhaalt zelf niets; elke actie is opnieuw veilig.
/// </summary>
public sealed class AzureGuestGateway : IGuestGateway
{
    private static readonly TimeSpan MaximumGuestWait = TimeSpan.FromMinutes(60);

    private static readonly IReadOnlyDictionary<GuestStep, string> Scripts =
        new Dictionary<GuestStep, string>
        {
            [GuestStep.FirstStart] = EmbeddedScript("wait-first-start"),
            [GuestStep.Enforcement] = EmbeddedScript("wait-enforcement"),
            [GuestStep.Register] = EmbeddedScript("start-register"),
            [GuestStep.Probe] = EmbeddedScript("run-probe"),
        };

    private readonly ArmHttpClient client;
    private readonly IReadOnlyDictionary<string, AzureDeploymentScope> scopes;
    private readonly TimeProvider timeProvider;

    /// <summary>
    /// Maakt de gastkoppeling.
    /// </summary>
    /// <param name="client">ARM-client.</param>
    /// <param name="scopes">Per abonnement en regio de resourcegroep van de VM's.</param>
    /// <param name="timeProvider">Klok.</param>
    public AzureGuestGateway(
        ArmHttpClient client,
        IEnumerable<AzureDeploymentScope> scopes,
        TimeProvider? timeProvider = null)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        ArgumentNullException.ThrowIfNull(scopes);
        this.scopes = scopes.ToDictionary(scope => scope.StableId, StringComparer.Ordinal);
        this.timeProvider = timeProvider ?? TimeProvider.System;
    }

    public async Task<PortCallResult<GuestStartOutcome>> StartAsync(
        GuestStartRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var step = request.Key.Step;
        var (scope, command) = Resolve(request.Key);
        var (defaultWait, margin) = Timing(step);
        var wait = request.GuestWait ?? defaultWait;
        if (wait < TimeSpan.Zero || wait > MaximumGuestWait)
        {
            throw new ArgumentException("The guest wait must be 0 to 60 minutes.", nameof(request));
        }

        var token = request.RegistrationToken;
        if ((step == GuestStep.Register) != (token is not null))
        {
            throw new ArgumentException(
                "The registration step needs a token and no other step takes one.",
                nameof(request));
        }

        if (token is not null && token.ExpiresAtUtc <= timeProvider.GetUtcNow())
        {
            return new PortCallResult<GuestStartOutcome>(
                false,
                azureErrorCode: "RegistrationTokenExpired",
                azureErrorMessage: "The registration token has expired; request a new one.");
        }

        var calls = new ArmCalls(client);
        var read = await calls.SendAsync(
                HttpMethod.Get,
                command,
                GovernorCallKind.ArmRead,
                cancellationToken)
            .ConfigureAwait(false);
        if (read.Succeeded)
        {
            return calls.Success(GuestStartOutcome.AlreadyExists);
        }

        if (read.StatusCode != HttpStatusCode.NotFound)
        {
            return calls.Failure<GuestStartOutcome>();
        }

        var secondsName = step == GuestStep.Register ? "EnforcementWaitSeconds" : "WaitSeconds";
        var body = new
        {
            location = scope.Region,
            properties = new
            {
                asyncExecution = true,
                source = new { script = Scripts[step] },
                timeoutInSeconds = (int)(wait + margin).TotalSeconds,
                parameters = step == GuestStep.Probe
                    ? []
                    : new[]
                    {
                        new
                        {
                            name = secondsName,
                            value = ((int)wait.TotalSeconds).ToString(CultureInfo.InvariantCulture),
                        },
                    },
                protectedParameters = token is null
                    ? []
                    : new[] { new { name = "RegistrationToken", value = token.Value } },
            },
        };
        var put = await calls.SendAsync(
                HttpMethod.Put,
                command,
                GovernorCallKind.ArmWrite,
                cancellationToken,
                body)
            .ConfigureAwait(false);
        calls.AddCost(GovernorCallKind.ComputeUpdateVm);
        return put.Succeeded
            ? calls.Success(GuestStartOutcome.Submitted)
            : calls.Failure<GuestStartOutcome>();
    }

    public async Task<PortCallResult<GuestObservation>> ReadAsync(
        GuestStepRequest request,
        CancellationToken cancellationToken)
    {
        var (_, command) = Resolve(request);
        var calls = new ArmCalls(client);
        var read = await calls.SendAsync(
                HttpMethod.Get,
                new Uri($"{command.AbsoluteUri}&$expand=instanceView"),
                GovernorCallKind.ArmRead,
                cancellationToken)
            .ConfigureAwait(false);
        if (read.StatusCode == HttpStatusCode.NotFound)
        {
            return calls.Success(new GuestObservation(GuestReadState.NotFound, timeProvider.GetUtcNow()));
        }

        return read.Succeeded
            ? calls.Success(GuestReportReader.Read(read.Body, request.Step, timeProvider.GetUtcNow()))
            : calls.Failure<GuestObservation>();
    }

    public async Task<PortCallResult<bool>> RemoveAsync(
        GuestStepRequest request,
        CancellationToken cancellationToken)
    {
        var (_, command) = Resolve(request);
        var calls = new ArmCalls(client);
        var delete = await calls.SendAsync(
                HttpMethod.Delete,
                command,
                GovernorCallKind.ArmDelete,
                cancellationToken)
            .ConfigureAwait(false);
        return delete.Succeeded || delete.StatusCode == HttpStatusCode.NotFound
            ? calls.Success(true)
            : calls.Failure<bool>();
    }

    // Een naam per stap, poging, boot en aanroep: verwijderde namen komen niet terug.
    private (AzureDeploymentScope Scope, Uri Command) Resolve(GuestStepRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        ArgumentOutOfRangeException.ThrowIfNegative(request.BootGeneration, nameof(request));
        ArgumentOutOfRangeException.ThrowIfLessThan(request.Call, 1, nameof(request));
        var seat = request.Seat;
        if (!scopes.TryGetValue($"{seat.Pool.SubscriptionId}|{seat.Pool.Region}", out var scope))
        {
            throw new InvalidOperationException($"No deployment scope exists for '{seat.Pool.StableId}'.");
        }

        var name = string.Create(
            CultureInfo.InvariantCulture,
            $"rise-{GuestReportReader.Slug(request.Step)}-a{seat.Resources.Attempt}-b{request.BootGeneration}-c{request.Call}");
        return (scope, new Uri(
            $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(scope.SubscriptionId)}/resourceGroups/{Uri.EscapeDataString(scope.ResourceGroupName)}/providers/Microsoft.Compute/virtualMachines/{Uri.EscapeDataString(seat.Resources.VmName)}/runCommands/{name}?api-version={ArmApiVersions.Compute}"));
    }

    // Wachttijd in de VM en de marge daarbovenop voor de time-out van de Run Command.
    private static (TimeSpan Wait, TimeSpan Margin) Timing(GuestStep step) =>
        step switch
        {
            GuestStep.FirstStart => (TimeSpan.FromMinutes(25), TimeSpan.FromMinutes(5)),
            GuestStep.Enforcement => (TimeSpan.FromMinutes(14), TimeSpan.FromMinutes(5)),
            GuestStep.Register => (TimeSpan.FromMinutes(5), TimeSpan.FromMinutes(20)),
            _ => (TimeSpan.Zero, TimeSpan.FromMinutes(10)),
        };

    private static string EmbeddedScript(string name)
    {
        var resource = $"Rise.Azure.Guest.{name}.ps1";
        using var stream = typeof(AzureGuestGateway).Assembly.GetManifestResourceStream(resource)
            ?? throw new InvalidOperationException($"Missing embedded guest script '{resource}'.");
        using var reader = new StreamReader(stream, Encoding.UTF8);
        return reader.ReadToEnd();
    }
}
