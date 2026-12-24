using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;

namespace Tiny11Options.Launcher.Headless;

// tiny11maker.ps1 runs from a temporary folder that HeadlessRunner deletes when the
// build ends. Two things would therefore end up in there and be lost, the finished ISO
// included: a relative path, because the script's working directory is that folder, and
// the script's own defaults for -ScratchDir and -OutputPath, which are next to the script.
// So every path argument is made absolute against the caller's directory, and the two
// defaults are always passed explicitly.
internal static class HeadlessPaths
{
    // The value parameters of tiny11maker.ps1 in declaration order, which is also the
    // order in which PowerShell binds arguments without a name. Keep in step with its
    // param block (HeadlessPathsTests checks this).
    internal static readonly string[] ValueParameters =
        { "Source", "Config", "ImageIndex", "Edition", "ScratchDir", "OutputPath" };

    internal static readonly string[] SwitchParameters =
        { "NonInteractive", "FastBuild", "NoPostBootCleanup", "Internal" };

    private static readonly string[] PathParameters = { "Source", "Config", "ScratchDir", "OutputPath" };

    // PowerShell's common parameters count too when it decides whether an abbreviation
    // such as -Out is unique.
    private static readonly string[] CommonValueParameters =
        { "ErrorAction", "WarningAction", "InformationAction", "ErrorVariable", "WarningVariable",
          "InformationVariable", "OutVariable", "OutBuffer", "PipelineVariable" };

    private static readonly string[] CommonSwitches = { "Verbose", "Debug" };

    // What tiny11maker.ps1 accepts as a drive letter: E, E: or E:\
    private static readonly Regex DriveLetter = new(@"^[a-zA-Z](:\\?)?$", RegexOptions.CultureInvariant);

    public static string[] Resolve(string[] args, string callerDirectory, string defaultScratchDir)
    {
        var result = new List<string>(args);
        var bound = Bind(args);

        foreach (var name in PathParameters)
        {
            if (!bound.TryGetValue(name, out var at)) continue;
            var value = args[at.Index][at.Offset..];
            if (string.IsNullOrWhiteSpace(value)) continue;
            if (name == "Source" && DriveLetter.IsMatch(value)) continue;
            result[at.Index] = args[at.Index][..at.Offset] + MakeAbsolute(value, callerDirectory);
        }

        var scratch = Default("ScratchDir", MakeAbsolute(defaultScratchDir, callerDirectory));
        // The same place the UI fills in: next to the scratch folder, not inside it.
        Default("OutputPath", Path.Combine(Path.GetDirectoryName(scratch) ?? scratch, "tiny11.iso"));
        return result.ToArray();

        // Returns the value the script will see. An empty value counts as not given,
        // because that is how the script reads it.
        string Default(string name, string value)
        {
            if (!bound.TryGetValue(name, out var at))
            {
                result.Add("-" + name);
                result.Add(value);
                return value;
            }
            var given = result[at.Index][at.Offset..];
            if (!string.IsNullOrWhiteSpace(given)) return given;
            result[at.Index] = result[at.Index][..at.Offset] + value;
            return value;
        }
    }

    private static string MakeAbsolute(string path, string callerDirectory) =>
        Path.TrimEndingDirectorySeparator(Path.GetFullPath(path, callerDirectory));

    // Finds which argument holds the value of which parameter, by PowerShell's rules:
    // names ignore case and may be abbreviated while they stay unique, "-Name:value" is one
    // argument, and values without a name fill the parameters that are left, in order.
    // An argument PowerShell will reject is left for PowerShell to report.
    private static Dictionary<string, (int Index, int Offset)> Bind(string[] args)
    {
        var bound = new Dictionary<string, (int Index, int Offset)>();
        var unnamed = new List<int>();

        for (int i = 0; i < args.Length; i++)
        {
            if (!IsParameterName(args[i]))
            {
                unnamed.Add(i);
                continue;
            }

            var colon = args[i].IndexOf(':');
            var name = FullName(colon < 0 ? args[i][1..] : args[i][1..colon]);
            if (name is not null && (SwitchParameters.Contains(name) || CommonSwitches.Contains(name))) continue;

            (int, int) at;
            if (colon >= 0 && colon + 1 < args[i].Length) at = (i, colon + 1);
            else if (i + 1 < args.Length && !IsParameterName(args[i + 1])) at = (++i, 0);
            else continue;
            if (name is not null) bound[name] = at;
        }

        var free = ValueParameters.Where(p => !bound.ContainsKey(p)).ToArray();
        for (int n = 0; n < Math.Min(free.Length, unnamed.Count); n++) bound[free[n]] = (unnamed[n], 0);
        return bound;
    }

    private static bool IsParameterName(string arg) =>
        arg.Length > 1 && arg[0] == '-' && (char.IsLetter(arg[1]) || arg[1] is '_' or '?');

    private static string? FullName(string given)
    {
        var all = ValueParameters.Concat(SwitchParameters).Concat(CommonValueParameters).Concat(CommonSwitches).ToArray();
        var exact = all.FirstOrDefault(p => p.Equals(given, StringComparison.OrdinalIgnoreCase));
        if (exact is not null) return exact;
        var candidates = all.Where(p => p.StartsWith(given, StringComparison.OrdinalIgnoreCase)).ToArray();
        return candidates.Length == 1 ? candidates[0] : null;
    }
}
