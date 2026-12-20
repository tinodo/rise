namespace Rise.Core;

public static class BufferPolicy
{
    internal const long MaximumProbabilityIterations = 1_000_000;

    public static BufferResult Calculate(
        long requiredVms,
        BufferEvidence evidence,
        BufferParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(evidence);
        parameters ??= BufferParameters.Default;
        ValidateRequiredVms(requiredVms);

        var effectiveAttempts = EffectiveAttempts(evidence, parameters);
        var effectiveFailures = EffectiveFailures(evidence, parameters);
        var posterior = PosteriorParameters(evidence, parameters);
        var calculated = CalculateBetaBinomialBuffer(
            requiredVms,
            posterior,
            parameters.TargetProbability);
        var start = parameters.FixedExtraVms
            ?? (parameters.StartBasisPoints is int startBasisPoints
                ? CeilingBasisPoints(requiredVms, startBasisPoints)
                : CalculateStartBuffer(requiredVms, parameters));
        var floor = CeilingBasisPoints(requiredVms, parameters.FloorBasisPoints);

        long extraVms = parameters.Mode switch
        {
            BufferMode.Adaptive when parameters.StartBasisPoints is not null =>
                Math.Min(start, Math.Max(floor, calculated)),
            BufferMode.Adaptive => Math.Max(floor, calculated),
            BufferMode.Calculated => calculated,
            BufferMode.FixedPercentage => start,
            _ => throw new ArgumentOutOfRangeException(nameof(parameters)),
        };

        var probability = CalculateProbability(
            requiredVms,
            extraVms,
            evidence,
            parameters);

        return new BufferResult(
            extraVms,
            calculated,
            start,
            floor,
            effectiveAttempts,
            effectiveFailures,
            posterior,
            probability);
    }

    public static long CalculateCalculatedBuffer(
        long requiredVms,
        BufferEvidence evidence,
        BufferParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(evidence);
        parameters ??= BufferParameters.Default;
        var posterior = PosteriorParameters(evidence, parameters);
        return CalculateBetaBinomialBuffer(
            requiredVms,
            posterior,
            parameters.TargetProbability);
    }

    public static BufferProbability CalculateProbability(
        long requiredVms,
        long extraVms,
        BufferEvidence evidence,
        BufferParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(evidence);
        parameters ??= BufferParameters.Default;
        ValidateRequiredVms(requiredVms);
        ValidateExtraVms(extraVms);
        if (extraVms > long.MaxValue - requiredVms)
        {
            throw new ArgumentOutOfRangeException(
                nameof(extraVms),
                "Required and extra VMs must fit in a 64-bit count.");
        }

        if (requiredVms == 0)
        {
            return new BufferProbability(
                1,
                parameters.TargetProbability,
                1 - parameters.TargetProbability);
        }

        var posterior = PosteriorParameters(evidence, parameters);
        var trials = checked(requiredVms + extraVms);
        var probability = Math.Clamp(
            Math.Exp(BetaBinomialLogCdf(
                extraVms,
                trials,
                posterior)),
            0,
            1);

        return new BufferProbability(
            probability,
            parameters.TargetProbability,
            probability - parameters.TargetProbability);
    }

    public static BetaParameters PosteriorParameters(
        BufferEvidence evidence,
        BufferParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(evidence);
        parameters ??= BufferParameters.Default;

        var alpha = parameters.PriorFailureProbability * parameters.PriorStrength
            + EffectiveFailures(evidence, parameters);
        var beta = (1 - parameters.PriorFailureProbability) * parameters.PriorStrength
            + EffectiveAttempts(evidence, parameters)
            - EffectiveFailures(evidence, parameters);
        return Cap(new BetaParameters(alpha, beta), parameters.StrengthCap);
    }

    public static double ClopperPearsonUpper(
        long attempts,
        long failures,
        double confidence = 0.95)
    {
        if (attempts < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(attempts));
        }

        if (failures < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(failures));
        }

        if (failures > attempts)
        {
            throw new ArgumentException(
                "Failures cannot exceed attempts.",
                nameof(failures));
        }

        if (!double.IsFinite(confidence) || confidence is <= 0 or >= 1)
        {
            throw new ArgumentOutOfRangeException(nameof(confidence));
        }

        var lower = 0.0;
        var upper = 1.0;
        var threshold = 1 - confidence;

        for (var iteration = 0; iteration < 200; iteration++)
        {
            var midpoint = (lower + upper) / 2;
            if (BinomialCdf(failures, attempts, midpoint) > threshold)
            {
                lower = midpoint;
            }
            else
            {
                upper = midpoint;
            }
        }

        return (lower + upper) / 2;
    }

    public static double BetaBinomialShortfall(
        long extraVms,
        long trials,
        BetaParameters parameters)
    {
        ValidateExtraVms(extraVms);

        if (trials < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(trials));
        }

        if (extraVms >= trials)
        {
            return 0;
        }

        var logCdf = BetaBinomialLogCdf(
            extraVms,
            trials,
            parameters);
        return Math.Clamp(
            -BufferNumerics.Expm1(logCdf),
            0,
            1);
    }

    internal static double BetaBinomialLogCdf(
        long extraVms,
        long trials,
        BetaParameters parameters)
    {
        ValidateExtraVms(extraVms);

        if (trials < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(trials));
        }

        if (extraVms >= trials)
        {
            return 0;
        }

        if (extraVms > MaximumProbabilityIterations)
        {
            throw new ArgumentOutOfRangeException(
                nameof(extraVms),
                $"Beta-binomial probability evaluation is limited to {MaximumProbabilityIterations} failure terms.");
        }

        var logProbability = BufferNumerics.LogBeta(
            parameters.Alpha,
            trials + parameters.Beta)
            - BufferNumerics.LogBeta(parameters.Alpha, parameters.Beta);
        var logCdf = logProbability;

        for (long index = 0; index < extraVms; index++)
        {
            logProbability += Math.Log(trials - index)
                + Math.Log(index + parameters.Alpha)
                - Math.Log(index + 1)
                - Math.Log(trials - index - 1 + parameters.Beta);
            logCdf = BufferNumerics.LogAdd(logCdf, logProbability);
        }

        return logCdf;
    }

    private static long CalculateBetaBinomialBuffer(
        long requiredVms,
        BetaParameters parameters,
        double targetProbability)
    {
        ValidateRequiredVms(requiredVms);

        if (requiredVms == 0)
        {
            return 0;
        }

        var allowedShortfall = 1 - targetProbability;
        if (CalculateShortfall(requiredVms, 0, parameters) <= allowedShortfall)
        {
            return 0;
        }

        long lower = 0;
        long upper = 1;
        while (CalculateShortfall(requiredVms, upper, parameters) > allowedShortfall)
        {
            lower = upper;
            if (upper > long.MaxValue / 2)
            {
                throw new OverflowException("The required buffer cannot be represented.");
            }

            upper *= 2;
        }

        while (upper - lower > 1)
        {
            var midpoint = lower + ((upper - lower) / 2);
            if (CalculateShortfall(requiredVms, midpoint, parameters) > allowedShortfall)
            {
                lower = midpoint;
            }
            else
            {
                upper = midpoint;
            }
        }

        return upper;
    }

    private static double CalculateShortfall(
        long requiredVms,
        long extraVms,
        BetaParameters parameters)
    {
        var trials = checked(requiredVms + extraVms);
        return BetaBinomialShortfall(extraVms, trials, parameters);
    }

    private static long CalculateStartBuffer(
        long requiredVms,
        BufferParameters parameters)
    {
        var prior = Cap(
            PriorParameters(parameters),
            parameters.StrengthCap);
        return CalculateBetaBinomialBuffer(
            requiredVms,
            prior,
            parameters.TargetProbability);
    }

    private static BetaParameters PriorParameters(BufferParameters parameters)
    {
        return new BetaParameters(
            parameters.PriorFailureProbability * parameters.PriorStrength,
            (1 - parameters.PriorFailureProbability) * parameters.PriorStrength);
    }

    private static BetaParameters Cap(
        BetaParameters parameters,
        double strengthCap)
    {
        var strength = parameters.Alpha + parameters.Beta;
        if (strength <= strengthCap)
        {
            return parameters;
        }

        var scale = strengthCap / strength;
        return new BetaParameters(
            parameters.Alpha * scale,
            parameters.Beta * scale);
    }

    private static long CeilingBasisPoints(long count, int basisPoints)
    {
        var whole = (count / BufferParameters.BasisPointScale) * basisPoints;
        var remainder = count % BufferParameters.BasisPointScale;
        var partial = ((remainder * basisPoints) + BufferParameters.BasisPointScale - 1)
            / BufferParameters.BasisPointScale;
        return whole + partial;
    }

    private static double BinomialCdf(long upperFailures, long trials, double q)
    {
        if (upperFailures >= trials)
        {
            return 1;
        }

        if (q <= 0)
        {
            return upperFailures >= 0 ? 1 : 0;
        }

        if (q >= 1)
        {
            return 0;
        }

        var logProbability = trials * BufferNumerics.Log1p(-q);
        var logCdf = logProbability;
        for (long index = 0; index < upperFailures; index++)
        {
            logProbability += Math.Log(trials - index)
                + Math.Log(q)
                - Math.Log(index + 1)
                - BufferNumerics.Log1p(-q);
            logCdf = BufferNumerics.LogAdd(logCdf, logProbability);
        }

        return Math.Min(1, Math.Exp(logCdf));
    }

    private static void ValidateRequiredVms(long requiredVms)
    {
        if (requiredVms < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(requiredVms));
        }
    }

    private static void ValidateExtraVms(long extraVms)
    {
        if (extraVms < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(extraVms));
        }
    }

    private static double EffectiveAttempts(
        BufferEvidence evidence,
        BufferParameters parameters)
    {
        return parameters.SensitivityMode && parameters.ProbeWeight == 1
            ? checked(evidence.FirstAttempts + evidence.ProbeAttempts)
            : evidence.EffectiveAttempts(parameters.ProbeWeight);
    }

    private static double EffectiveFailures(
        BufferEvidence evidence,
        BufferParameters parameters)
    {
        return parameters.SensitivityMode && parameters.ProbeWeight == 1
            ? checked(evidence.FirstFailures + evidence.ProbeFailures)
            : evidence.EffectiveFailures(parameters.ProbeWeight);
    }
}
