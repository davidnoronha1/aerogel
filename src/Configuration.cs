using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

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
            return new Configuration(doc);
        }

        private readonly JsonDocument _doc;

        public static Configuration FromFile(FileInfo configFile)
        {
            if (!configFile.Exists)
                throw new FileNotFoundException("Config file not found", configFile.FullName);

            using var stream = configFile.OpenRead();
            return new Configuration(JsonDocument.Parse(stream));
        }

        public static Configuration FromString(string jsonDoc)
        {
            return new Configuration(JsonDocument.Parse(jsonDoc));
        }

        public Configuration(JsonDocument doc)
        {
            _doc = doc;
        }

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
