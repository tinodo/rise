namespace Rise.Core;

public sealed record RateLimitFeedback
{
    public RateLimitFeedback(
        long? remainingArmReads = null,
        long? remainingArmWrites = null,
        long? remainingArmDeletes = null,
        TimeSpan? retryAfter = null)
    {
        ValidateNonNegative(
            remainingArmReads,
            nameof(remainingArmReads));
        ValidateNonNegative(
            remainingArmWrites,
            nameof(remainingArmWrites));
        ValidateNonNegative(
            remainingArmDeletes,
            nameof(remainingArmDeletes));
        if (retryAfter < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(retryAfter));
        }

        RemainingArmReads = remainingArmReads;
        RemainingArmWrites = remainingArmWrites;
        RemainingArmDeletes = remainingArmDeletes;
        RetryAfter = retryAfter;
    }

    public long? RemainingArmReads { get; }

    public long? RemainingArmWrites { get; }

    public long? RemainingArmDeletes { get; }

    public TimeSpan? RetryAfter { get; }

    private static void ValidateNonNegative(
        long? value,
        string parameterName)
    {
        if (value < 0)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }
}
