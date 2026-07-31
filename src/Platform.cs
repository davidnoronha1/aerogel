using System.Diagnostics;

namespace Aerogel
{
    static class Platform
    {
        // ── Browser discovery ─────────────────────────────────────────────────

        public static string? FindBrowserPath()
        {
            if (OperatingSystem.IsWindows()) return FindBrowserWindows();
            if (OperatingSystem.IsMacOS())   return FindBrowserMac();
            if (OperatingSystem.IsLinux())   return FindBrowserLinux();
            return null;
        }

        private static string? FindBrowserWindows()
        {
            var relativePaths = new[]
            {
                @"Google\Chrome\Application\chrome.exe",
                @"Microsoft\Edge\Application\msedge.exe",
                @"BraveSoftware\Brave-Browser\Application\brave.exe",
            };
            var roots = new[]
            {
                Environment.GetEnvironmentVariable("ProgramFiles"),
                Environment.GetEnvironmentVariable("ProgramFiles(x86)"),
                Environment.GetEnvironmentVariable("LocalAppData"),
            };
            return roots.Where(r => r != null)
                        .SelectMany(r => relativePaths.Select(rel => Path.Combine(r!, rel)))
                        .FirstOrDefault(File.Exists);
        }

        private static string? FindBrowserMac()
        {
            var paths = new[]
            {
                "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
                "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
            };
            return paths.FirstOrDefault(File.Exists);
        }

        private static string? FindBrowserLinux()
        {
            var binaries = new[] { "google-chrome", "microsoft-edge", "brave-browser", "chromium", "chromium-browser" };
            var searchPaths = new[] { "/usr/bin/", "/usr/local/bin/", "/snap/bin/", "/var/lib/flatpak/exports/bin/" };
            return binaries.SelectMany(b => searchPaths.Select(p => Path.Combine(p, b)))
                           .FirstOrDefault(File.Exists);
        }

        // ── Stale-browser cleanup ─────────────────────────────────────────────

        public static void KillBrowsersUsingDir(string userDataDir, ILogger logger)
        {
            var names = OperatingSystem.IsWindows()
                ? new[] { "chrome", "msedge", "brave", "chromium" }
                : OperatingSystem.IsMacOS()
                    ? new[] { "Google Chrome", "Chromium", "Brave Browser", "Microsoft Edge" }
                    : new[] { "chrome", "google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "brave-browser", "msedge" };

            foreach (var name in names)
            {
                foreach (var proc in Process.GetProcessesByName(name))
                {
                    try
                    {
                        var cmdline = GetProcessCommandLine(proc);
                        if (cmdline != null && cmdline.Contains(userDataDir, StringComparison.Ordinal))
                        {
                            logger.LogInformation($"Killing stale browser {name} (pid {proc.Id})");
                            proc.Kill(entireProcessTree: true);
                            proc.WaitForExit(3000);
                        }
                    }
                    catch { }
                }
            }
        }

        public static string? GetProcessCommandLine(Process proc)
        {
            try
            {
                if (OperatingSystem.IsLinux())
                    return File.ReadAllText($"/proc/{proc.Id}/cmdline").Replace('\0', ' ');

                if (OperatingSystem.IsMacOS())
                {
                    var psi = new ProcessStartInfo("ps", $"-p {proc.Id} -o args=")
                        { RedirectStandardOutput = true, UseShellExecute = false };
                    using var p = Process.Start(psi)!;
                    var output = p.StandardOutput.ReadToEnd();
                    p.WaitForExit();
                    return output;
                }

                if (OperatingSystem.IsWindows())
                {
                    var psi = new ProcessStartInfo("wmic", $"process where ProcessId={proc.Id} get CommandLine /format:list")
                        { RedirectStandardOutput = true, UseShellExecute = false };
                    using var p = Process.Start(psi)!;
                    var output = p.StandardOutput.ReadToEnd();
                    p.WaitForExit();
                    return output;
                }
            }
            catch { }
            return null;
        }

        // ── Shortcut management ───────────────────────────────────────────────

        public const string ShortcutWrappedSentinel = "# aerogel-wrapped";

        public static string GetShortcutFolder()
        {
            if (OperatingSystem.IsWindows())
                return Environment.GetFolderPath(Environment.SpecialFolder.Programs);

            if (OperatingSystem.IsLinux())
            {
                var xdgDataHome = Environment.GetEnvironmentVariable("XDG_DATA_HOME")
                    ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "share");
                return Path.Combine(xdgDataHome, "applications");
            }

            if (OperatingSystem.IsMacOS())
                return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Applications");

            throw new PlatformNotSupportedException();
        }

        public static IEnumerable<string> FindShortcutsByContent(string substring)
        {
            var folder = GetShortcutFolder();
            var pattern = OperatingSystem.IsWindows() ? "*.lnk"
                        : OperatingSystem.IsMacOS()   ? "*.app"
                        : "*.desktop";

            return Directory.EnumerateFiles(folder, pattern, SearchOption.AllDirectories)
                .Where(file => File.ReadLines(file)
                    .Any(line => line.Contains(substring, StringComparison.OrdinalIgnoreCase)));
        }

        public static void WrapShortcutWithPreCommand(string shortcutPath, string preCommand)
        {
            if (OperatingSystem.IsLinux())        WrapDesktopFile(shortcutPath, preCommand);
            else if (OperatingSystem.IsWindows()) WrapLnkFile(shortcutPath, preCommand);
            else if (OperatingSystem.IsMacOS())   WrapAppBundle(shortcutPath, preCommand);
            else throw new PlatformNotSupportedException();
        }

        private static void WrapDesktopFile(string shortcutPath, string preCommand)
        {
            var lines = File.ReadAllLines(shortcutPath).ToList();
            if (lines.Any(l => l == ShortcutWrappedSentinel)) return;

            int execIndex = lines.FindIndex(l => l.StartsWith("Exec="));
            if (execIndex == -1) throw new InvalidOperationException("No Exec= line found");

            string originalExec = lines[execIndex]["Exec=".Length..];
            lines[execIndex] = $"Exec={preCommand} --browserPrefix \"{originalExec}\"";
            lines.Insert(0, ShortcutWrappedSentinel);
            File.WriteAllLines(shortcutPath, lines);
        }

        private static void WrapLnkFile(string shortcutPath, string preCommand)
        {
            throw new NotImplementedException("Windows shortcut wrapping is not yet supported");
        }

        private static void WrapAppBundle(string shortcutPath, string preCommand)
        {
            string macOsDir = Path.Combine(shortcutPath, "Contents", "MacOS");
            string[] executables = Directory.GetFiles(macOsDir);
            if (executables.Length == 0) throw new InvalidOperationException("No executable found in .app bundle");

            string execPath = executables[0];
            string originalExec = File.ReadAllText(execPath).Trim();
            if (originalExec.Contains(ShortcutWrappedSentinel)) return;

            File.WriteAllText(execPath, $"""
                #!/bin/bash
                {ShortcutWrappedSentinel}
                exec {preCommand} --browserPrefix "{originalExec}"
                """);
        }
    }
}
