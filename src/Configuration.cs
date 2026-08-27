using System.Text.Json;

namespace Aerogel
{
    class Configuration : IDisposable
    {
        public Configuration GetConfig(string path)
        {
            if (!TryResolvePath(path, out var element))
                throw new KeyNotFoundException($"Config path '{path}' not found");

            if (element.ValueKind != JsonValueKind.Object)
                throw new InvalidOperationException($"'{path}' is not a JSON object");

            // JsonElement is tied to the parent JsonDocument, so we must clone
            var doc = JsonDocument.Parse(element.GetRawText());
            return new Configuration(doc, filePath);
        }

        private readonly JsonDocument _doc;
        public readonly string? filePath;

        public static Configuration FromFile(FileInfo configFile)
        {
            if (!configFile.Exists)
                throw new FileNotFoundException("Config file not found", configFile.FullName);

            using var stream = configFile.OpenRead();
            return new Configuration(JsonDocument.Parse(stream), configFile.FullName);
        }

        public static Configuration FromString(string jsonDoc)
        {
            return new Configuration(JsonDocument.Parse(jsonDoc));
        }

        public Configuration(JsonDocument doc, string? _filePath = null)
        {
            filePath = _filePath;
            _doc = doc;
        }

        // ---------------- MICROAPP CONFIG ----------------

        public string? AppId => GetNullable<string>("appId");
        public bool FileServer => Get("fileServer", true);
        public int Port => Get("port", 8080);
        public string? AppDirectory => GetNullable<string>("appDirectory");
        public bool LaunchBrowser => Get("launchBrowser", true);
        public string Browser => Get("browser", "auto", new[] { "auto", "chrome", "firefox" });
        public List<string>? LoadLibrary => GetList<string>("loadLibrary");
        public string? Package => GetNullable<string>("package");
        public string BrowserDataDir => AppId != null ? 
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "aerogel", AppId) : 
            Path.Combine(Path.GetTempPath(), "aerogel");

        // ---------------- REQUIRED ----------------

        public T Get<T>(string path)
        {
            if (!TryResolvePath(path, out var element))
                throw new KeyNotFoundException($"Config path '{path}' not found");

            return ConvertElement<T>(element, path);
        }

        public List<T>? GetList<T>(string path)
        {
            if (!TryResolvePath(path, out var elements))
                return null;

            var arr = new List<T>();
            foreach (var element in elements.EnumerateArray())
            {
                arr.Add(ConvertElement<T>(element));
            }
            return arr;
        }

        // ---------------- DEFAULT VALUE ----------------

        public T Get<T>(string path, T defaultValue)
        {
            if (!TryResolvePath(path, out var element))
                return defaultValue;

            return ConvertElement<T>(element, path);
        }

        // ---------------- NULLABLE ----------------

        public T? GetNullable<T>(string path)
        {
            if (!TryResolvePath(path, out var element))
                return default;

            return ConvertElement<T>(element, path);
        }

        // ---------------- WITH ALLOWED VALUES ----------------

        public T Get<T>(string path, IEnumerable<T> allowedValues)
        {
            var value = Get<T>(path);

            if (!allowedValues.Contains(value))
            {
                throw new ArgumentException(
                    $"Value '{value}' for '{path}' is not in allowed set: {string.Join(", ", allowedValues)}");
            }

            return value;
        }

        public T Get<T>(string path, T defaultValue, IEnumerable<T> allowedValues)
        {
            var value = Get(path, defaultValue);

            if (!allowedValues.Contains(value))
            {
                throw new ArgumentException(
                    $"Value '{value}' for '{path}' is not in allowed set: {string.Join(", ", allowedValues)}");
            }

            return value;
        }

        // ---------------- INTERNALS ----------------

        private bool TryResolvePath(string path, out JsonElement element)
        {
            var parts = path.Split(new[] { ':', '.' }, StringSplitOptions.RemoveEmptyEntries);

            element = _doc.RootElement;

            foreach (var part in parts)
            {
                if (element.ValueKind != JsonValueKind.Object ||
                    !element.TryGetProperty(part, out element))
                    return false;
            }

            return true;
        }

        private static T ConvertElement<T>(JsonElement element, string path = "")
        {
            try
            {
                if (typeof(T) == typeof(string))
                    return (T)(object)element.GetString()!;

                if (typeof(T) == typeof(int))
                    return (T)(object)element.GetInt32();

                if (typeof(T) == typeof(long))
                    return (T)(object)element.GetInt64();

                if (typeof(T) == typeof(double))
                    return (T)(object)element.GetDouble();

                if (typeof(T) == typeof(bool))
                    return (T)(object)element.GetBoolean();

                throw new NotSupportedException($"Type '{typeof(T).Name}' is not supported");
            }
            catch (Exception e)
            {
                throw new InvalidOperationException(
                    $"Failed to convert '{path}' to {typeof(T).Name}", e);
            }
        }

        public void Dispose()
        {
            _doc.Dispose();
        }
    }
}
