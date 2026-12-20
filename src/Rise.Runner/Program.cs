namespace Rise.Runner;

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
        return await RiseRunApplication
            .RunAsync(
                args,
                Console.Out,
                Console.Error,
                cancellationToken: cancellation.Token)
            .ConfigureAwait(false);
    }
}
