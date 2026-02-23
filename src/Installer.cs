using System.ComponentModel;
using System.Threading.Tasks;
using Microsoft.Extensions.Logging;

namespace Aerogel
{
	class Installer
	{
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

		public Installer(ILogger logger, Configuration initCfg)
		{
			_logger = logger;
			cfg = initCfg.GetConfig("installer");
		}

		public async Task PerformInstallation()
		{
			await DisplayInstallPage();
		}
	}
}