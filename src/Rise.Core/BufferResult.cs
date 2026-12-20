namespace Rise.Core;

public sealed record BufferResult(
    long ExtraVms,
    long CalculatedExtraVms,
    long StartExtraVms,
    long FloorExtraVms,
    double EffectiveAttempts,
    double EffectiveFailures,
    BetaParameters Posterior,
    BufferProbability Probability);
