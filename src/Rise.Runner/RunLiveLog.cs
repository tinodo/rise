using System.Globalization;
using System.Text;
using Rise.Azure;

namespace Rise.Runner;

public sealed class RunLiveLog : IDisposable
{
    private readonly TextWriter output;
    private readonly StreamWriter file;
    private readonly TimeProvider timeProvider;
    private readonly object sync = new();
    private bool disposed;

    public RunLiveLog(
        string path,
        TextWriter output,
        TimeProvider? timeProvider = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        this.output = output
            ?? throw new ArgumentNullException(nameof(output));
        this.timeProvider = timeProvider ?? TimeProvider.System;
        var directory = System.IO.Path.GetDirectoryName(path);
        if (!string.IsNullOrWhiteSpace(directory))
        {
            Directory.CreateDirectory(directory);
        }

        var stream = new FileStream(
            path,
            FileMode.Append,
            FileAccess.Write,
            FileShare.Read);
        file = new StreamWriter(
            stream,
            new UTF8Encoding(
                encoderShouldEmitUTF8Identifier: false))
        {
            AutoFlush = true,
            NewLine = "\n",
        };
        Path = path;
    }

    public string Path { get; }

    public void Phase(string message)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(message);
        Write($"FASE {message}");
    }

    public void ArmStarted(ArmHttpRequestStarted request)
    {
        ArgumentNullException.ThrowIfNull(request);
        var (path, apiVersion, query) = SafeRequestParts(
            request.RequestUri);
        var querySuffix = request.Method == HttpMethod.Get
            && query.Length > 0
            ? $" query={query}"
            : string.Empty;
        Write(
            $"ARM-start {request.Method.Method} {path} api={apiVersion}{querySuffix}");
    }

    public void ArmCompleted(ArmHttpEvidence evidence)
    {
        ArgumentNullException.ThrowIfNull(evidence);
        var (path, apiVersion, query) = SafeRequestParts(
            evidence.RequestUri);
        var querySuffix = evidence.Method == HttpMethod.Get
            && query.Length > 0
            ? $" query={query}"
            : string.Empty;
        var duration = evidence.Duration
            .TotalMilliseconds
            .ToString("0", CultureInfo.InvariantCulture);
        var line =
            $"ARM {evidence.Method.Method} {path} api={apiVersion}{querySuffix} status={FormatStatus(evidence.StatusCode)} duur={duration}ms request={Value(evidence.RequestId)} correlation={Value(evidence.CorrelationRequestId)} arm-r={Value(evidence.RemainingSubscriptionReads)} arm-w={Value(evidence.RemainingSubscriptionWrites)} arm-d={Value(evidence.RemainingSubscriptionDeletes)} global-w={Value(evidence.RemainingGlobalWrites)} resource={Value(evidence.RemainingResources)}";
        if (evidence.StatusCode >= 400)
        {
            line +=
                $" foutcode={Value(evidence.ErrorCode)} bericht=\"{EscapeForLog(evidence.ErrorMessage)}\"";
        }

        Write(line);
    }

    public void Probe(RunCommandDiagnostic diagnostic)
    {
        ArgumentNullException.ThrowIfNull(diagnostic);
        var output = Preview(
            diagnostic.Output,
            80);
        var error = Preview(
            diagnostic.Error,
            80);
        Write(
            $"PROBE {diagnostic.VmName} poging={diagnostic.Attempt} provisioning={Value(diagnostic.ProvisioningState)} execution={Value(diagnostic.ExecutionState)} exit={Value(diagnostic.ExitCode)} bewijs={(diagnostic.Succeeded ? "ja" : "nee")} output=\"{EscapeForLog(output)}\" error=\"{EscapeForLog(error)}\" reden=\"{EscapeForLog(diagnostic.Reason)}\"");
    }

    public void Seat(
        int seatNumber,
        int attempt,
        string state,
        string operationPhase,
        string reason)
    {
        Write(
            $"SEAT {seatNumber} poging={attempt} state={state} phase={operationPhase} reden=\"{EscapeForLog(reason)}\"");
    }

    public void Dispose()
    {
        lock (sync)
        {
            if (disposed)
            {
                return;
            }

            file.Dispose();
            output.Flush();
            disposed = true;
        }
    }

    private void Write(string message)
    {
        var line =
            $"{timeProvider.GetUtcNow():O} {message}";
        lock (sync)
        {
            ObjectDisposedException.ThrowIf(
                disposed,
                this);
            output.WriteLine(line);
            output.Flush();
            file.WriteLine(line);
            file.Flush();
        }
    }

    private static (string Path, string ApiVersion, string Query)
        SafeRequestParts(string rawUri)
    {
        if (!Uri.TryCreate(
            rawUri,
            UriKind.Absolute,
            out var uri))
        {
            return ("<ongeldige-uri>", "-", string.Empty);
        }

        var apiVersion = QueryValue(
            uri.Query,
            "api-version");
        return (
            uri.AbsolutePath,
            string.IsNullOrWhiteSpace(apiVersion)
                ? "-"
                : apiVersion,
            SafeQuery(uri.Query));
    }

    private static string QueryValue(
        string query,
        string name)
    {
        foreach (var pair in query.TrimStart('?').Split(
            '&',
            StringSplitOptions.RemoveEmptyEntries))
        {
            var equals = pair.IndexOf('=');
            var key = equals < 0 ? pair : pair[..equals];
            if (!Uri.UnescapeDataString(key).Equals(
                name,
                StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }

            return equals < 0
                ? string.Empty
                : Uri.UnescapeDataString(
                    pair[(equals + 1)..]);
        }

        return string.Empty;
    }

    private static string SafeQuery(string query)
    {
        var values = new List<string>();
        foreach (var pair in query.TrimStart('?').Split(
            '&',
            StringSplitOptions.RemoveEmptyEntries))
        {
            var equals = pair.IndexOf('=');
            var key = Uri.UnescapeDataString(
                equals < 0 ? pair : pair[..equals]);
            if (!key.Equals("$expand", StringComparison.OrdinalIgnoreCase)
                && !key.Equals(
                    "$filter",
                    StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }

            var value = equals < 0
                ? string.Empty
                : Uri.UnescapeDataString(
                    pair[(equals + 1)..]);
            values.Add(
                value.Length == 0
                    ? key
                    : $"{key}={value}");
        }

        return string.Join("&", values);
    }

    private static string FormatStatus(int status) =>
        status <= 0
            ? "geannuleerd"
            : status.ToString(
                CultureInfo.InvariantCulture);

    private static string EscapeForLog(string? value) =>
        string.IsNullOrWhiteSpace(value)
            ? "-"
            : value
                .Replace("\"", "'", StringComparison.Ordinal)
                .Replace("\r", " ", StringComparison.Ordinal)
                .Replace("\n", " ", StringComparison.Ordinal);

    private static string Preview(
        string? value,
        int maximumLength)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            return string.Empty;
        }

        var collapsed = string.Join(
            " ",
            value.Split(
                (char[]?)null,
                StringSplitOptions.RemoveEmptyEntries));
        return collapsed.Length <= maximumLength
            ? collapsed
            : collapsed[..maximumLength];
    }

    private static string Value<T>(T? value) =>
        value is null
            ? "-"
            : value.ToString() ?? "-";
}
