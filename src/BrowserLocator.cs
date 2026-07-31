namespace Aerogel
{
    static class BrowserLocator
    {
        public static string? GetBrowserPath() => Platform.FindBrowserPath();
    }
}
