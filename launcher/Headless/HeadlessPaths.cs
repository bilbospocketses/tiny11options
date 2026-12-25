using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;

namespace Tiny11Options.Launcher.Headless;

// Args: what tiny11maker.ps1 gets. ScratchDir and Source: what a canceled build leaves to
// clean up; Source is null when none was given.
internal sealed record HeadlessScriptArgs(string[] Args, string ScratchDir, string? Source);

// tiny11maker.ps1 runs from a folder of the launcher that all its runs share. The script's
// own defaults for -ScratchDir and -OutputPath are next to the script, and neither the
// work folders nor the ISO belong there. Both values are therefore always
// passed explicitly, and every path is made absolute against the caller's directory.
//
// -NonInteractive is added when it is missing: a headless run has no window to fall back
// to, and is already elevated.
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

    public static HeadlessScriptArgs Resolve(string[] args, string callerDirectory, string defaultScratchDir, string defaultOutputPath)
    {
        var result = new List<string>(args);
        var bound = Bind(args, out var switches);

        foreach (var name in PathParameters)
        {
            if (!bound.TryGetValue(name, out var at)) continue;
            var value = args[at.Index][at.Offset..];
            if (string.IsNullOrWhiteSpace(value)) continue;
            if (name == "Source" && DriveLetter.IsMatch(value)) continue;
            // A separator at the end of the output path says that it is a folder, and the script refuses that.
            var path = name == "OutputPath" ? Path.GetFullPath(value, callerDirectory) : MakeAbsolute(value, callerDirectory);
            result[at.Index] = args[at.Index][..at.Offset] + path;
        }

        var ownScratch = bound.TryGetValue("ScratchDir", out var given) && !string.IsNullOrWhiteSpace(result[given.Index][given.Offset..]);
        var scratch = Default("ScratchDir", MakeAbsolute(defaultScratchDir, callerDirectory));
        // With a scratch folder of the caller's choice, the ISO goes into it, as up to v1.0.31: that drive may have been
        // picked because the system drive is too small. The build and its cleanup delete only their own folders in there.
        Default("OutputPath", ownScratch ? Path.Combine(scratch, "tiny11.iso") : MakeAbsolute(defaultOutputPath, callerDirectory));
        if (!switches.Contains("NonInteractive")) result.Add("-NonInteractive");

        var source = bound.TryGetValue("Source", out var s) ? result[s.Index][s.Offset..] : null;
        return new HeadlessScriptArgs(result.ToArray(), scratch, string.IsNullOrWhiteSpace(source) ? null : source);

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
    private static Dictionary<string, (int Index, int Offset)> Bind(string[] args, out HashSet<string> switches)
    {
        switches = new HashSet<string>();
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
            if (name is not null && (SwitchParameters.Contains(name) || CommonSwitches.Contains(name)))
            {
                switches.Add(name);
                continue;
            }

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
