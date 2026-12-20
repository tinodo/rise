namespace Rise.Core;

public readonly record struct BufferProbability(
    double Probability,
    double TargetProbability,
    double DistanceToTarget)
{
    public bool MeetsTarget => DistanceToTarget >= 0;
}
