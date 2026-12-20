using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace Rise.Core;

public sealed record NamingPolicy
{
    public const int MaximumComputerNameLength = 15;
    public const int MaximumEncodedSeatNumber = 46_656;
    public const int ExamCodeLength = 10;

    public NamingPolicy(string prefix = "rise")
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(prefix);
        var normalized = prefix.Trim().ToLowerInvariant();
        if (normalized.Length > 16
            || normalized.Any(character =>
                !char.IsAsciiLetterOrDigit(character)
                && character != '-')
            || normalized[0] == '-'
            || normalized[^1] == '-')
        {
            throw new ArgumentException(
                "The prefix must be 1-16 ASCII letters, digits, or non-edge hyphens.",
                nameof(prefix));
        }

        Prefix = normalized;
    }

    public string Prefix { get; }

    public static NamingPolicy Default { get; } = new();

    public SeatResourceNames For(
        string examId,
        int seatNumber,
        int attempt,
        SeatRole role = SeatRole.Exam) =>
        ForAllocatedCode(
            StableExamCode(examId, role),
            seatNumber,
            attempt,
            role);

    public SeatResourceNames ForAllocatedCode(
        string examCode,
        int seatNumber,
        int attempt,
        SeatRole role = SeatRole.Exam)
    {
        ValidateExamCode(examCode);
        ValidateSeatAndAttempt(seatNumber, attempt);
        var roleCode = role switch
        {
            SeatRole.Exam => "e",
            SeatRole.Buffer => "b",
            SeatRole.Canary => "c",
            _ => throw new ArgumentOutOfRangeException(nameof(role)),
        };
        var stem = $"{Prefix}-{examCode}-{roleCode}-{seatNumber:D5}-a{attempt}";
        return new SeatResourceNames(
            $"vm-{stem}",
            $"nic-{stem}",
            $"osdisk-{stem}",
            ComputerName(examCode, seatNumber, attempt),
            attempt);
    }

    public string VmName(
        string examId,
        int seatNumber,
        int attempt,
        SeatRole role = SeatRole.Exam) =>
        For(examId, seatNumber, attempt, role).VmName;

    public string NicName(
        string examId,
        int seatNumber,
        int attempt,
        SeatRole role = SeatRole.Exam) =>
        For(examId, seatNumber, attempt, role).NicName;

    public string OsDiskName(
        string examId,
        int seatNumber,
        int attempt,
        SeatRole role = SeatRole.Exam) =>
        For(examId, seatNumber, attempt, role).OsDiskName;

    public string ComputerName(
        string examId,
        int seatNumber,
        int attempt,
        SeatRole role = SeatRole.Exam) =>
        For(examId, seatNumber, attempt, role).ComputerName;

    public static string StableExamCode(
        string examId,
        SeatRole role = SeatRole.Exam) =>
        DeriveExamCode(examId, role, 0);

    public string AllocateExamCode(
        string examId,
        IReadOnlySet<string> occupiedCodes,
        SeatRole role = SeatRole.Exam)
    {
        ArgumentNullException.ThrowIfNull(occupiedCodes);
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        for (var nonce = 0; nonce < int.MaxValue; nonce++)
        {
            var candidate = DeriveExamCode(
                examId,
                role,
                nonce);
            if (!occupiedCodes.Contains(candidate))
            {
                return candidate;
            }
        }

        throw new InvalidOperationException(
            "No deterministic exam code is available.");
    }

    public static void ValidateExamCode(string examCode)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examCode);
        if (examCode.Length != ExamCodeLength
            || examCode.Any(character =>
                !char.IsAsciiLetterLower(character)
                && !char.IsAsciiDigit(character)))
        {
            throw new ArgumentException(
                "An exam code must be exactly ten lowercase base-36 characters.",
                nameof(examCode));
        }
    }

    private static string DeriveExamCode(
        string examId,
        SeatRole role,
        int nonce)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        if (nonce < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(nonce));
        }

        var hash = SHA256.HashData(
            Encoding.UTF8.GetBytes(
                string.Create(
                    System.Globalization.CultureInfo.InvariantCulture,
                    $"{examId.Trim()}|{(int)role}|{nonce}")));
        const long modulus = 36L * 36 * 36 * 36 * 36
            * 36 * 36 * 36 * 36 * 36;
        var value = (long)(
            BinaryPrimitives.ReadUInt64LittleEndian(hash)
            % (ulong)modulus);
        return ToBase36(value, ExamCodeLength);
    }

    private static string ComputerName(
        string code,
        int seatNumber,
        int attempt)
    {
        var seat = ToBase36(seatNumber - 1, 3);
        return $"r{code}{seat}{attempt}";
    }

    private static void ValidateSeatAndAttempt(
        int seatNumber,
        int attempt)
    {
        if (seatNumber is < 1 or > MaximumEncodedSeatNumber)
        {
            throw new ArgumentOutOfRangeException(nameof(seatNumber));
        }

        if (attempt is < 1 or > 9)
        {
            throw new ArgumentOutOfRangeException(nameof(attempt));
        }
    }

    private static string ToBase36(long value, int width)
    {
        const string alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
        Span<char> buffer = stackalloc char[width];
        for (var index = width - 1; index >= 0; index--)
        {
            buffer[index] = alphabet[(int)(value % 36)];
            value /= 36;
        }

        return new string(buffer);
    }
}

public sealed record ExamCodeAssignment
{
    public ExamCodeAssignment(
        string examId,
        SeatRole role,
        string code)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        NamingPolicy.ValidateExamCode(code);
        ExamId = examId.Trim();
        Role = role;
        Code = code;
    }

    public string ExamId { get; }

    public SeatRole Role { get; }

    public string Code { get; }
}

public sealed record ExamCodeAllocation(
    ExamCodeAssignment Assignment,
    ExamCodeRegistry Registry);

public sealed record ExamCodeRegistry
{
    public ExamCodeRegistry(
        IEnumerable<ExamCodeAssignment>? assignments = null)
    {
        var list = RecordLists.Copy(
            (assignments ?? []).Select(assignment =>
                assignment ?? throw new ArgumentException(
                    "Assignments cannot contain null.",
                    nameof(assignments)))
                .OrderBy(assignment => assignment.Code, StringComparer.Ordinal)
                .ThenBy(assignment => assignment.ExamId, StringComparer.Ordinal));
        foreach (var assignment in list)
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(assignment.ExamId);
            NamingPolicy.ValidateExamCode(assignment.Code);
        }

        var duplicateCode = list
            .GroupBy(assignment => assignment.Code, StringComparer.Ordinal)
            .FirstOrDefault(group =>
                group.Select(item => (item.ExamId, item.Role))
                    .Distinct()
                    .Count() > 1);
        if (duplicateCode is not null)
        {
            throw new ArgumentException(
                $"Exam code '{duplicateCode.Key}' is assigned more than once.",
                nameof(assignments));
        }

        var duplicateExam = list
            .GroupBy(
                assignment => (assignment.ExamId, assignment.Role))
            .FirstOrDefault(group => group.Count() > 1);
        if (duplicateExam is not null)
        {
            throw new ArgumentException(
                $"Exam '{duplicateExam.Key.ExamId}' is assigned more than once for role {duplicateExam.Key.Role}.",
                nameof(assignments));
        }

        Assignments = list;
    }

    public IReadOnlyList<ExamCodeAssignment> Assignments { get; }

    public static ExamCodeRegistry Empty { get; } = new();

    public ExamCodeAllocation Allocate(
        string examId,
        SeatRole role = SeatRole.Exam,
        NamingPolicy? naming = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        var normalizedId = examId.Trim();
        if (Assignments.Any(assignment =>
            assignment.ExamId == normalizedId
            && assignment.Role == role))
        {
            throw new InvalidOperationException(
                $"Exam '{normalizedId}' already has an assigned code for role {role}.");
        }

        var policy = naming ?? NamingPolicy.Default;
        var code = policy.AllocateExamCode(
            normalizedId,
            Assignments
                .Select(assignment => assignment.Code)
                .ToHashSet(StringComparer.Ordinal),
            role);
        var assignment = new ExamCodeAssignment(
            normalizedId,
            role,
            code);
        return new ExamCodeAllocation(
            assignment,
            new ExamCodeRegistry(
                Assignments.Append(assignment)));
    }

    public ExamCodeAssignment Get(
        string examId,
        SeatRole role = SeatRole.Exam) =>
        Assignments.SingleOrDefault(assignment =>
            assignment.ExamId == examId.Trim()
            && assignment.Role == role)
        ?? throw new KeyNotFoundException(
            $"Exam '{examId}' has no code for role {role}.");
}
