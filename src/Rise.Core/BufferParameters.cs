namespace Rise.Core;

public sealed record BufferParameters
{
    public const int BasisPointScale = 10_000;

    public BufferParameters(
        BufferMode mode = BufferMode.Adaptive,
        int? startBasisPoints = null,
        int floorBasisPoints = 200,
        double targetProbability = 0.9999,
        double priorFailureProbability = 0.02,
        double priorStrength = 100,
        double strengthCap = 1_000,
        double probeWeight = 0.25,
        bool sensitivityMode = false,
        long? fixedExtraVms = null)
    {
        if (!Enum.IsDefined(mode))
        {
            throw new ArgumentOutOfRangeException(nameof(mode));
        }

        if (startBasisPoints is < 0 or > BasisPointScale)
        {
            throw new ArgumentOutOfRangeException(nameof(startBasisPoints));
        }

        if (floorBasisPoints is < 0 or > BasisPointScale)
        {
            throw new ArgumentOutOfRangeException(nameof(floorBasisPoints));
        }

        if (mode == BufferMode.Adaptive
            && startBasisPoints is not null
            && floorBasisPoints > startBasisPoints)
        {
            throw new ArgumentException(
                "The floor cannot exceed the start percentage.",
                nameof(floorBasisPoints));
        }

        if (fixedExtraVms < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(fixedExtraVms));
        }

        if (mode == BufferMode.FixedPercentage
            && startBasisPoints is null
            && fixedExtraVms is null)
        {
            throw new ArgumentException(
                "A fixed policy requires start basis points or a fixed VM count.",
                nameof(startBasisPoints));
        }

        if (mode == BufferMode.FixedPercentage
            && startBasisPoints is not null
            && fixedExtraVms is not null)
        {
            throw new ArgumentException(
                "A fixed policy cannot specify both a percentage and a VM count.",
                nameof(fixedExtraVms));
        }

        if (mode != BufferMode.FixedPercentage && fixedExtraVms is not null)
        {
            throw new ArgumentException(
                "A fixed VM count requires the fixed policy mode.",
                nameof(fixedExtraVms));
        }

        ValidateProbability(targetProbability, nameof(targetProbability));
        ValidateProbability(priorFailureProbability, nameof(priorFailureProbability));
        ValidatePositive(priorStrength, nameof(priorStrength));
        ValidatePositive(strengthCap, nameof(strengthCap));

        if (!double.IsFinite(probeWeight)
            || probeWeight < 0
            || probeWeight > 1
            || probeWeight == 1 && !sensitivityMode)
        {
            throw new ArgumentOutOfRangeException(
                nameof(probeWeight),
                sensitivityMode
                    ? "Probe weight must be finite and in [0, 1]."
                    : "Probe weight must be finite and in [0, 1); use sensitivity mode for 1.");
        }

        Mode = mode;
        StartBasisPoints = startBasisPoints;
        FloorBasisPoints = floorBasisPoints;
        TargetProbability = targetProbability;
        PriorFailureProbability = priorFailureProbability;
        PriorStrength = priorStrength;
        StrengthCap = strengthCap;
        ProbeWeight = probeWeight;
        SensitivityMode = sensitivityMode;
        FixedExtraVms = fixedExtraVms;
    }

    public BufferMode Mode { get; }

    public int? StartBasisPoints { get; }

    public int FloorBasisPoints { get; }

    public double TargetProbability { get; }

    public double PriorFailureProbability { get; }

    public double PriorStrength { get; }

    public double StrengthCap { get; }

    public double ProbeWeight { get; }

    public bool SensitivityMode { get; }

    public long? FixedExtraVms { get; }

    public static BufferParameters Default { get; } = new();

    private static void ValidatePositive(double value, string parameterName)
    {
        if (!double.IsFinite(value) || value <= 0)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }

    private static void ValidateProbability(double value, string parameterName)
    {
        if (!double.IsFinite(value) || value is <= 0 or >= 1)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }
}
