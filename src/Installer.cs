namespace Aerogel
{
	class Installer
	{
		Configuration cfg;
		ILogger _logger;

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

		public async Task InstallShortcuts()
		{
			_logger.LogInformation("Starting shortcut verification and installation if needed!");
			if (cfg.AppId == null)
			{
				_logger.LogError("AppId is null, cannot verify shortcuts without AppId");
				return;
			}
			foreach (var shortcut in Platform.FindShortcutsByContent(cfg.AppId))
			{
				_logger.LogInformation("Found shortcut: {Shortcut}", shortcut);
				var selfPath = Environment.ProcessPath;
				_logger.LogInformation("Got path to self: {SelfPath}", selfPath);
				string workingDir = Path.GetDirectoryName(cfg.filePath)!;
				Platform.WrapShortcutWithPreCommand(shortcut, $"\"{selfPath}\" --config \"{cfg.filePath}\" --workingDir \"{workingDir}\"");
				break;
			}
		}

		async Task DisplayInstallPage()
		{
			_logger.LogInformation("Starting installation!");
			await Application.Microapp(_logger, cfg);
		}
	}
}
