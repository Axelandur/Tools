# csharp-array-null-scanner

A PowerShell scanner that finds a very common C# bug: **writing to elements of a
reference-type array whose elements were never instantiated** — which throws a
`NullReferenceException` at runtime.

## The bug pattern

```csharp
m_items = new RecordItem[rowCount];   // allocates the ARRAY only

for (int i = 0; i < rowCount; i++)
{
    // MISSING: m_items[i] = new RecordItem();
    m_items[i].Id     = source.GetValue<long>(i, "id");       // 💥 NullReferenceException
    m_items[i].LinkId = source.GetValue<long>(i, "linkId");
    m_items[i].Name   = source.GetValue<string>(i, "name");
}
```

`new T[n]` only allocates the array itself. For reference types every element is
`null` until an instance is assigned to it. Any member access on an element before
that assignment throws.

The scanner finds array initialisations (`name = new Type[size];`) and reports
member writes on elements of that array (`name[i].Member = ...`) that happen
**before** any element assignment (`name[i] = ...`) in the same scope.

## Usage

```powershell
# Place the script anywhere inside your solution folder.
# By default it scans the PARENT folder of the script and all subfolders.
.\Find-UninitializedArrayWrites.ps1

# Scan an explicit folder
.\Find-UninitializedArrayWrites.ps1 -RootPath C:\Git\MySolution

# Write a CSV report
.\Find-UninitializedArrayWrites.ps1 -RootPath C:\Git\MySolution -ReportPath findings.csv

# Also report reads / method calls on potentially null elements
.\Find-UninitializedArrayWrites.ps1 -IncludeReads

# Get the findings as objects for further processing
.\Find-UninitializedArrayWrites.ps1 -PassThru | Out-GridView
```

### Parameters

| Parameter | Description |
|---|---|
| `-RootPath` | Root folder of the scan. Default: parent folder of the script. |
| `-ReportPath` | Optional CSV report path. |
| `-IncludeReads` | Also report non-write dereferences (`arr[i].Member` reads, method calls). |
| `-PassThru` | Emit finding objects to the pipeline. |

The script exits with code `1` when findings exist and `0` otherwise, so it can be
used as a CI gate.

### Example output

```
C:\Git\MySolution\Provider\RecordLoader.cs
  [MemberWrite] line 24: m_items[i].Id = source.GetValue<long>(i, "id");
    array 'm_items' (RecordItem[]) initialised in line 20: m_items = new RecordItem[rowCount];
    -> element may still be null here, missing 'm_items[i] = new RecordItem();'
```

## How it works

1. Recursively collects every `*.cs` file below `-RootPath`
   (skipping `bin`, `obj`, `.git`, `.vs`, `packages`, `node_modules`, `TestResults`).
2. Strips string literals and comments so they cannot cause false matches.
3. Finds `name = new Type[size];` initialisations of non-value-type arrays.
4. Follows each array through its enclosing scope (brace tracking) and flags
   `name[index].Member = ...` writes that occur before any `name[index] = ...`
   element assignment. The trace stops when the scope ends or the array is
   re-initialised.

## Known limitations (heuristic, not a compiler)

- Once **any** element assignment (`arr[x] = ...`) is seen, all later writes are
  considered safe — it does not prove every index was covered.
- Elements filled through helpers (`Array.Fill`, methods that receive the array,
  out/ref parameters) are not recognised and may produce false positives.
- Jagged arrays (`new T[n][]`) and generic element types (`new List<T>[n]`) are
  not matched.
- Custom **structs** are indistinguishable from classes by text analysis; struct
  arrays may be reported even though they cannot be null.

Treat every finding as a *candidate* and verify it in context.

## Sample

[`samples/RecordLoader.cs`](samples/RecordLoader.cs) contains the buggy
pattern, the corrected version, and a value-type case the scanner must ignore —
useful as a self-test:

```powershell
.\Find-UninitializedArrayWrites.ps1 -RootPath .\samples
```
