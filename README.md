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

`new T[n]` only allocates the array itself. For a **reference type** (class, record,
interface) every element is `null` until an instance is assigned to it, so any member
access on an element before that assignment throws. For a **value type** (struct,
enum, primitive) every element is default-initialised, so the exact same code is
perfectly safe.

The scanner finds array initialisations (`name = new Type[size];`) and reports
member writes on elements of that array (`name[i].Member = ...`) that happen
**before** any element assignment (`name[i] = ...`) in the same scope.

## Class vs. struct resolution

The bug only exists for **reference types**. To avoid false positives on value
types, the scanner first indexes every type declared in the scanned files:

- `class` / `record` / `interface` → reference type → **reported** as a real candidate
- `struct` / `record struct` / `enum` → value type → **skipped** (elements are never null)
- built-in primitives (`int`, `long`, `bool`, …) → skipped
- a type that is **not** declared in the scanned files (external / framework type) →
  reported with a *"type kind unknown"* note so you can verify it by hand

So if the element type — and your real bug was exactly this case — is a `class`
declared anywhere in the solution, it is flagged with confidence; if it turns out to
be a `struct`, the scanner now stays quiet instead of crying wolf.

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
    array 'm_items' (RecordItem[], class (reference type)) initialised in line 20: m_items = new RecordItem[rowCount];
    -> element may still be null here, missing 'm_items[i] = new RecordItem();'

3 potential NullReferenceException site(s) in 1 file(s) - 3 confirmed reference type(s), 0 unknown type(s) (1 file(s) scanned).
```

## How it works

1. Recursively collects every `*.cs` file below `-RootPath`
   (skipping `bin`, `obj`, `.git`, `.vs`, `packages`, `node_modules`, `TestResults`).
2. Strips string literals and comments so they cannot cause false matches.
3. **Pass 1 — type index:** records every `class` / `record` / `interface` /
   `struct` / `record struct` / `enum` declaration found in the scanned files.
4. **Pass 2 — findings:** finds `name = new Type[size];` initialisations, resolves
   the element type against the index, and skips it when it is a value type.
5. Follows each remaining array through its enclosing scope (brace tracking) and
   flags `name[index].Member = ...` writes that occur before any `name[index] = ...`
   element assignment. The trace stops when the scope ends or the array is
   re-initialised.

## Known limitations (heuristic, not a compiler)

- Once **any** element assignment (`arr[x] = ...`) is seen, all later writes are
  considered safe — it does not prove every index was covered.
- Elements filled through helpers (`Array.Fill`, methods that receive the array,
  out/ref parameters) are not recognised and may produce false positives.
- Jagged arrays (`new T[n][]`) and generic element types (`new List<T>[n]`) are
  not matched.
- A type is classified as class vs. struct only if it is **declared in the scanned
  files**. External / framework types are reported with a *"type kind unknown"*
  note — verify those manually. (Set `-RootPath` to the solution root so the type
  index is complete.)
- Two different types with the same simple name (e.g. a `class` and a `struct` both
  named `Item` in different namespaces) are not disambiguated; the first declaration
  found wins.

Treat every finding as a *candidate* and verify it in context.

## Sample

[`samples/RecordLoader.cs`](samples/RecordLoader.cs) contains the buggy
pattern (a `class` array — reported), the corrected version, a primitive-array
case, and a `struct` array that the scanner must resolve and ignore — useful as a
self-test:

```powershell
.\Find-UninitializedArrayWrites.ps1 -RootPath .\samples
```
