using Rise.Simulation;

namespace Rise.Sim;

public static class Program
{
    public static async Task<int> Main(string[] args) =>
        await RiseSimApplication
            .RunAsync(args, Console.Out, Console.Error)
            .ConfigureAwait(false);
}
