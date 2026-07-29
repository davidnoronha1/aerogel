namespace Aerogel
{
	class Installer
	{

		static IEnumerable<string> FindShortcutsByContent(string substring)
		{
			string folder = GetShortcutFolder();
			string pattern = OperatingSystem.IsWindows() ? "*.lnk" :
							 OperatingSystem.IsMacOS() ? "*.app" : "*.desktop";

			return Directory.EnumerateFiles(folder, pattern, SearchOption.AllDirectories)
				.Where(file => File.ReadLines(file)
					.Any(line => line.Contains(substring, StringComparison.OrdinalIgnoreCase)));
		}

		static string GetShortcutFolder()
		{
			if (OperatingSystem.IsWindows())
				return Environment.GetFolderPath(Environment.SpecialFolder.Programs);

			if (OperatingSystem.IsLinux())
			{
				string xdgDataHome = Environment.GetEnvironmentVariable("XDG_DATA_HOME")
					?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "share");
				return Path.Combine(xdgDataHome, "applications");
			}

			if (OperatingSystem.IsMacOS())
				return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Applications");

			throw new PlatformNotSupportedException();
		}

		Configuration cfg;
		ILogger _logger;
		// Step 0. Show install page
		// Step 1. Find local installation of aerogel if any & install against that
		// Step 1.1 When manifest.json is requested -> rewrite on the fly to match a specific port
		// Step 2. Rely on PWA installation for shortcut and everything
		// Step 3. !!! Edit PWA shortcuts to launch native backend
		async Task DisplayInstallPage()
		{
			_logger.LogInformation("Starting installation!");
			await Application.Microapp(_logger, cfg);
		}

		async public Task InstallShortcuts()
		{
			_logger.LogInformation("Starting shortcut verification and installation if needed!");
			if (cfg.AppId == null)
			{
				_logger.LogError("AppId is null, cannot verify shortcuts without AppId");
				return;
			}
			foreach (var shortcut in FindShortcutsByContent(cfg.AppId))
			{
				_logger.LogInformation("Found shortcut: {Shortcut}", shortcut);
				var selfPath = Environment.ProcessPath;
				_logger.LogInformation("Got path to self: {SelfPath}", selfPath);
				string workingDir = Path.GetDirectoryName(cfg.filePath)!;
				WrapExecWithPreScript(shortcut, $"\"{selfPath}\" --config \"{cfg.filePath}\" --workingDir \"{workingDir}\"");
				
				break;
			}
		}

		static void WrapExecWithPreScript(string shortcutPath, string preCommand)
		{
			if (OperatingSystem.IsLinux())
				WrapDesktopFile(shortcutPath, preCommand);
			else if (OperatingSystem.IsWindows())
				WrapLnkFile(shortcutPath, preCommand);
			else if (OperatingSystem.IsMacOS())
				WrapAppBundle(shortcutPath, preCommand);
			else
				throw new PlatformNotSupportedException();
		}

		const string WrappedSentinel = "# aerogel-wrapped";

		// Linux: edit Exec= line in .desktop file
		static void WrapDesktopFile(string shortcutPath, string preCommand)
		{
			var lines = File.ReadAllLines(shortcutPath).ToList();

			if (lines.Any(l => l == WrappedSentinel)) return; // already wrapped

			int execIndex = lines.FindIndex(l => l.StartsWith("Exec="));
			if (execIndex == -1) throw new InvalidOperationException("No Exec= line found");

			string originalExec = lines[execIndex]["Exec=".Length..];

			// Pass the original browser command to aerogel via --browserPrefix
			// and let aerogel handle launching the browser itself
			lines[execIndex] = $"Exec={preCommand} --browserPrefix \"{originalExec}\"";
			lines.Insert(0, WrappedSentinel);

			File.WriteAllLines(shortcutPath, lines);
		}

		// Windows: wrap the target in a .bat and point the .lnk to it
		static void WrapLnkFile(string shortcutPath, string preCommand)
		{
			// TODO: Windows support
			throw new NotImplementedException("Windows shortcut wrapping is not yet supported");
		}

		// macOS: edit the CFBundleExecutable wrapper script inside the .app bundle
		static void WrapAppBundle(string shortcutPath, string preCommand)
		{
			// .app is a folder — find the executable inside MacOS/
			string macOsDir = Path.Combine(shortcutPath, "Contents", "MacOS");
			string[] executables = Directory.GetFiles(macOsDir);

			if (executables.Length == 0) throw new InvalidOperationException("No executable found in .app bundle");

			string execPath = executables[0];
			string originalExec = File.ReadAllText(execPath).Trim();

			// Skip if already wrapped
			if (originalExec.Contains(WrappedSentinel)) return;

			// Pass the original browser command to aerogel via --browserPrefix
			// and let aerogel handle launching the browser itself
			File.WriteAllText(execPath, $"""
				#!/bin/bash
				{WrappedSentinel}
				exec {preCommand} --browserPrefix "{originalExec}"
				""");
		}

		public Installer(ILogger logger, Configuration initCfg)
		{
			_logger = logger;
			cfg = initCfg.GetConfig("installer");

			if (cfg.GetNullable<string>("appId") != initCfg.GetNullable<string>("appId"))
			{
				_logger.LogError("Installer appId does not match main appId, Prefering main appId. Installer appId: {InstallerAppId}, Main appId: {MainAppId}", cfg.GetNullable<string>("appId"), initCfg.GetNullable<string>("appId"));
				throw new InvalidOperationException("Installer appId does not match main appId");
			}

			if (cfg.filePath == null)
			{
				_logger.LogError("Config not loaded, from file, Needs to be loaded from file for reproducability");
				throw new InvalidOperationException("Trying to install app with non-file config");
			}
		}

		public async Task PerformInstallation()
		{
			await DisplayInstallPage();
		}
	}
}