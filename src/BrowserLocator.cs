using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Collections.Generic;
using System.Linq;

public static class BrowserLocator
{
    public static string GetBrowserPath()
    {
        if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows)) return GetWindowsPath();
        if (RuntimeInformation.IsOSPlatform(OSPlatform.OSX)) return GetMacPath();
        if (RuntimeInformation.IsOSPlatform(OSPlatform.Linux)) return GetLinuxPath();
        return null;
    }

    private static string GetWindowsPath()
    {
        var relativePaths = new[]
        {
            @"Google\Chrome\Application\chrome.exe",
            @"Microsoft\Edge\Application\msedge.exe",
            @"BraveSoftware\Brave-Browser\Application\brave.exe"
        };

        var rootDirs = new[]
        {
            Environment.GetEnvironmentVariable("ProgramFiles"),
            Environment.GetEnvironmentVariable("ProgramFiles(x86)"),
            Environment.GetEnvironmentVariable("LocalAppData")
        };

        foreach (var root in rootDirs.Where(d => d != null))
        {
            foreach (var rel in relativePaths)
            {
                string fullPath = Path.Combine(root, rel);
                if (File.Exists(fullPath)) return fullPath;
            }
        }
        return null;
    }

    private static string GetMacPath()
    {
        var paths = new[]
        {
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
            "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"
        };

        return paths.FirstOrDefault(File.Exists);
    }

    private static string GetLinuxPath()
    {
        var binaries = new[] 
        { 
            "google-chrome", "microsoft-edge", "brave-browser",
            "chromium", "chromium-browser" 
        };
        
        var searchPaths = new[] { "/usr/bin/", "/usr/local/bin/", "/snap/bin/", "/var/lib/flatpak/exports/bin/" };

        foreach (var bin in binaries)
        {
            foreach (var p in searchPaths)
            {
                string fullPath = Path.Combine(p, bin);
                if (File.Exists(fullPath)) return fullPath;
            }
        }
        return null;
    }
}