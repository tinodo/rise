using System.Collections.ObjectModel;

namespace Rise.Core;

internal static class RecordLists
{
    public static ReadOnlyCollection<T> Copy<T>(IEnumerable<T>? values)
    {
        return Array.AsReadOnly(values?.ToArray() ?? []);
    }
}
