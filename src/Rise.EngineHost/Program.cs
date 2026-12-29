namespace Rise.EngineHost;

public static class Program
{
    public static async Task<int> Main(string[] args)
    {
        using var cancellation = new CancellationTokenSource();
        Console.CancelKeyPress += (_, eventArgs) =>
        {
            eventArgs.Cancel = true;
            cancellation.Cancel();
        };
        return await EngineHostApplication
            .RunAsync(args, Console.Out, Console.Error, AzureEnginePorts.Create, Task.Delay, cancellation.Token)
            .ConfigureAwait(false);
    }
}
