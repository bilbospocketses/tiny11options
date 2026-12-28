namespace Tiny11Options.Launcher.Subprocess;

/// <summary>
/// Shared path-arg quoting for powershell.exe command lines.
/// Mirrors the existing logic in HeadlessRunner.QuoteIfNeeded but factored
/// so BuildHandlers/CleanupHandlers/DismountSourceIsoIfApplicable can use
/// the same escaping discipline. v1.0.8 audit WARNING launcher B3.
///
/// Behavior:
/// - Empty / null input returns <c>""</c> (a quoted empty string -- pwsh sees an
///   empty arg, not a missing arg).
/// - If the input contains white space or a literal <c>"</c>, it is wrapped in <c>"..."</c> by the rules
///   Windows programs split a command line with: a backslash is an ordinary character, except in a run
///   that ends at a <c>"</c>, where each one has to be doubled. Without that, <c>D:\my scratch\</c> would
///   swallow the closing quote and every argument after it.
/// - Otherwise the input is returned as-is (no quotes added). Single-token
///   args don't need them.
/// </summary>
internal static class ArgQuoting
{
    public static string QuoteIfNeeded(string? s)
    {
        if (string.IsNullOrEmpty(s)) return "\"\"";
        if (s.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) return s;

        var quoted = new System.Text.StringBuilder("\"");
        var backslashes = 0;
        foreach (var c in s)
        {
            if (c == '\\')
            {
                backslashes++;
                continue;
            }
            quoted.Append('\\', c == '"' ? 2 * backslashes + 1 : backslashes).Append(c);
            backslashes = 0;
        }
        return quoted.Append('\\', 2 * backslashes).Append('"').ToString();
    }
}
