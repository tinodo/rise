namespace Rise.Core;

public sealed record BufferEvidence
{
    // Replacement attempts are deliberately absent: only first attempts inform q.
    public BufferEvidence(
        long firstAttempts = 0,
        long firstFailures = 0,
        long probeAttempts = 0,
        long probeFailures = 0)
    {
        ValidatePair(firstAttempts, firstFailures, nameof(firstAttempts), nameof(firstFailures));
        ValidatePair(probeAttempts, probeFailures, nameof(probeAttempts), nameof(probeFailures));

        FirstAttempts = firstAttempts;
        FirstFailures = firstFailures;
        ProbeAttempts = probeAttempts;
        ProbeFailures = probeFailures;
    }

    public long FirstAttempts { get; }

    public long FirstFailures { get; }

    public long ProbeAttempts { get; }

    public long ProbeFailures { get; }

    public static BufferEvidence None { get; } = new();

    public double EffectiveAttempts(double probeWeight)
    {
        BufferEvidenceValidator.ValidateProbeWeight(probeWeight);
        return FirstAttempts + (probeWeight * ProbeAttempts);
    }

    public double EffectiveFailures(double probeWeight)
    {
        BufferEvidenceValidator.ValidateProbeWeight(probeWeight);
        return FirstFailures + (probeWeight * ProbeFailures);
    }

    private static void ValidatePair(
        long attempts,
        long failures,
        string attemptsName,
        string failuresName)
    {
        if (attempts < 0)
        {
            throw new ArgumentOutOfRangeException(attemptsName);
        }

        if (failures < 0)
        {
            throw new ArgumentOutOfRangeException(failuresName);
        }

        if (failures > attempts)
        {
            throw new ArgumentException(
                "Failures cannot exceed attempts.",
                failuresName);
        }
    }
}

file static class BufferEvidenceValidator
{
    public static void ValidateProbeWeight(double probeWeight)
    {
        if (!double.IsFinite(probeWeight) || probeWeight is < 0 or >= 1)
        {
            throw new ArgumentOutOfRangeException(nameof(probeWeight));
        }
    }
}
