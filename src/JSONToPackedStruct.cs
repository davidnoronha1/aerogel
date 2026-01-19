using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using NJsonSchema;
using Microsoft.Extensions.Logging;

namespace Aerogel
{
    class JSONPacker : IDisposable
    {
        private readonly Dictionary<string, JsonSchema?> _schema;
        private readonly ILogger _logger; // Declare the logger
        private List<IntPtr> danglingPtrs = new List<IntPtr>();

        public JSONPacker(Dictionary<string, JsonSchema?> schemas, ILogger logger)
        {
            _schema = schemas;
            _logger = logger; // Initialize the logger
        }

        private void PackString(string str, Stream stream)
        {
            var strPtr = Marshal.StringToHGlobalAnsi(str);
            danglingPtrs.Add(strPtr); // Keep track of the pointer to free it later
            stream.Write(BitConverter.GetBytes((long)strPtr), 0, sizeof(long));
            stream.Write(BitConverter.GetBytes(utf8.GetByteCount(str)), 0, sizeof(int));
        }

        readonly Encoding utf8 = Encoding.UTF8;

        /// <summary>
        /// Packs a JsonElement into a stream without using a JSON schema.
        /// This method determines how to pack based solely on the JsonValueKind.
        /// </summary>
        /// <param name="element">The JsonElement to pack.</param>
        /// <param name="stream">The target stream.</param>
        void PackNode(JsonElement element, Stream stream)
        {
            _logger.LogDebug("[PackNode] Packing JSON {ValueKind} (Value: {RawText}) - Schema-agnostic.", element.ValueKind, element.GetRawText());

            switch (element.ValueKind)
            {
                case JsonValueKind.Object:
                    foreach (var property in element.EnumerateObject())
                    {
                        _logger.LogDebug("  [PackNode] Packing property: '{PropertyName}'", property.Name);
                        PackNode(property.Value, stream);
                    }
                    break;
                case JsonValueKind.Array:
                    foreach (var item in element.EnumerateArray())
                    {
                        PackNode(item, stream);
                    }
                    break;
                case JsonValueKind.String:
                    PackString(element.GetString() ?? string.Empty, stream);
                    break;
                case JsonValueKind.Number:
                    // Corrected number packing logic without goto
                    if (element.TryGetInt32(out int intValue))
                    {
                        stream.Write(BitConverter.GetBytes(intValue), 0, sizeof(int));
                    }
                    else if (element.TryGetInt64(out long longValue))
                    {
                        stream.Write(BitConverter.GetBytes(longValue), 0, sizeof(long));
                    }
                    else if (element.TryGetDouble(out double doubleValue))
                    {
                        stream.Write(BitConverter.GetBytes(doubleValue), 0, sizeof(double));
                    }
                    else if (element.TryGetDecimal(out decimal decimalValue))
                    {
                        _logger.LogWarning("  [PackNode] Warning: Decimal value found. Packing as double (potential precision loss).");
                        stream.Write(BitConverter.GetBytes((double)decimalValue), 0, sizeof(double));
                    }
                    else
                    {
                        _logger.LogError("  [PackNode] ERROR: Could not pack number {RawText}.", element.GetRawText());
                        throw new InvalidOperationException($"Could not pack number {element.GetRawText()}.");
                    }
                    break;
                case JsonValueKind.True:
                case JsonValueKind.False:
                    stream.WriteByte(element.GetBoolean() ? (byte)1 : (byte)0);
                    break;
                case JsonValueKind.Undefined:
                case JsonValueKind.Null:
                    stream.WriteByte(0);
                    break;

                default:
                    _logger.LogWarning("  [PackNode] Unhandled JsonValueKind: {ValueKind}", element.ValueKind);
                    break;
            }
        }

        public void Dispose()
        {
            // _logger.LogDebug("Disposing JSONPacker and freeing dangling pointers.");
            foreach (var ptr in danglingPtrs)
            {
                if (ptr != IntPtr.Zero)
                {
                    Marshal.FreeHGlobal(ptr);
                }
            }
            foreach (var handle in _pinnedHandles)
            {
                if (handle.IsAllocated)
                {
                    handle.Free();
                }
            }
            danglingPtrs.Clear();
        }

        /// <summary>
        /// Packs a JsonElement into a stream, guided by a JSON schema.
        /// If the schema does not specify a type, it delegates to the schema-agnostic PackNode.
        /// </summary>
        /// <param name="element">The JsonElement to pack.</param>
        /// <param name="stream">The target stream.</param>
        /// <param name="currentSchema">The JSON schema relevant to the current element.</param>
        void PackNodeSchema(JsonElement element, Stream stream, JsonSchema currentSchema)
        {
            _logger.LogDebug("[PackNodeSchema] Packing JSON {ValueKind} against schema {SchemaTitle} (Type: {SchemaType})",
                element.ValueKind, currentSchema.Title ?? currentSchema.Description ?? "No Title/Description", currentSchema.Type);

            // If the schema doesn't specify a type, or it's a generic schema (e.g., from additionalPropertiesSchema == null)
            // delegate to the schema-agnostic PackNode.
            if (currentSchema.Type == JsonObjectType.None &&
                currentSchema.Properties.Count == 0 &&
                currentSchema.Items == null)
            {
                throw new InvalidOperationException("Schema does not specify a type or properties. Cannot pack without a valid schema.");
            }

            switch (element.ValueKind)
            {
                case JsonValueKind.Object:
                    foreach (var propertyPair in currentSchema.Properties)
                    {
                        string propertyName = propertyPair.Key;
                        JsonSchema propertySchema = propertyPair.Value;

                        _logger.LogDebug("  [PackNodeSchema] Processing schema property: '{PropertyName}'. Expecting it to exist.", propertyName);

                        try
                        {
                            // Directly get the property. This will throw if the property is missing.
                            JsonElement propertyValue = element.GetProperty(propertyName);

                            _logger.LogDebug("    [PackNodeSchema] Found data for '{PropertyName}'. Packing...", propertyName);
                            PackNodeSchema(propertyValue, stream, propertySchema);
                        }
                        catch (System.Collections.Generic.KeyNotFoundException ex)
                        {
                            _logger.LogError(ex, "    [PackNodeSchema] ERROR: Required property '{PropertyName}' is missing in JSON data.", propertyName);
                            throw new InvalidOperationException($"Required property '{propertyName}' is missing.", ex);
                        }
                    }
                    // All other properties (additional properties) are completely ignored as per requirement.
                    break;

                case JsonValueKind.Array:
                    if (currentSchema.Items != null && currentSchema.Items.Count == 1)
                    {
                        var itemSchema = currentSchema.Items.First();
                        _logger.LogDebug("  [PackNodeSchema] Array with uniform item schema. Packing {ArrayLength} items.", element.GetArrayLength());
                        PackArray(element, stream, itemSchema);
                    }
                    else if (currentSchema.Item != null)
                    {
                        var itemSchema = currentSchema.Item;
                        _logger.LogDebug("  [PackNodeSchema] Array with item schema: {ItemSchemaTitle}. Packing {ArrayLength} items.", itemSchema.Title ?? "No Title", element.GetArrayLength());
                        PackArray(element, stream, itemSchema);
                    }
                    else
                    {
                        _logger.LogError("  [PackNodeSchema] ERROR: Array without item schema is not supported.");
                    }
                    break;

                case JsonValueKind.String:
                    _logger.LogDebug("  [PackNodeSchema] Packing string: {StringValue}", element.GetString());
                    PackString(element.GetString() ?? string.Empty, stream);
                    break;

                case JsonValueKind.Number:
                    _logger.LogDebug("  [PackNodeSchema] Packing number: {RawText}", element.GetRawText());
                    // Corrected number packing logic without goto
                    if (currentSchema.Type == JsonObjectType.Integer)
                    {
                        element.TryGetInt64(out long intValue);
                        stream.Write(BitConverter.GetBytes(intValue), 0, sizeof(long));
                    }
                    else if (currentSchema.Type == JsonObjectType.Number)
                    {
                        element.TryGetDouble(out double doubleValue);
                        stream.Write(BitConverter.GetBytes(doubleValue), 0, sizeof(double));
                    }
                    else
                    {
                        _logger.LogError("  [PackNodeSchema] ERROR: Unsupported number type in schema: {SchemaType}.", currentSchema.Type);
                        throw new InvalidOperationException($"Unsupported number type in schema: {currentSchema.Type}.");
                    }

                    break;

                case JsonValueKind.True:
                case JsonValueKind.False:
                    _logger.LogDebug("  [PackNodeSchema] Packing boolean: {BooleanValue}", element.GetBoolean());
                    stream.WriteByte(element.GetBoolean() ? (byte)1 : (byte)0);
                    break;

                case JsonValueKind.Undefined:
                case JsonValueKind.Null:
                    _logger.LogDebug("  [PackNodeSchema] Packing null/undefined.");
                    stream.WriteByte(0);
                    break;

                default:
                    _logger.LogWarning("  [PackNodeSchema] Unhandled JsonValueKind: {ValueKind}", element.ValueKind);
                    break;
            }
        }
        

        List<GCHandle> _pinnedHandles = new List<GCHandle>();
        void PackArray(JsonElement jsonElement, Stream stream, JsonSchema itemSchema)
        {
            _logger.LogDebug("Packing array with {ArrayLength} items against schema {ItemSchemaTitle}", jsonElement.GetArrayLength(), itemSchema.Title ?? "No Title");
            var packedItemSize = GetPackedSizeOfSchema(itemSchema);
            var arrayStream = new MemoryStream();

            for (int i = 0; i < jsonElement.GetArrayLength(); i++)
            {
                var item = jsonElement[i];
                _logger.LogDebug("Packing item {Index} of array", i);
                PackNodeSchema(item, arrayStream, itemSchema);
            }

            // Write the packed array to the main stream
            var arrayData = arrayStream.ToArray();
            var arrayHandle = GCHandle.Alloc(arrayData, GCHandleType.Pinned);
            _pinnedHandles.Add(arrayHandle); // Keep track of the pinned handle to free it later
            stream.Write(BitConverter.GetBytes((long)arrayHandle.AddrOfPinnedObject()), 0, sizeof(long)); // Pointer to the packed array
            stream.Write(BitConverter.GetBytes(jsonElement.GetArrayLength()), 0, sizeof(int)); // Length of the array
        }

        public static Span<byte> ReadNBytesFromPtr(IntPtr ptr, int count)
        {
            unsafe
            {
                byte* bytePtr = (byte*)ptr.ToPointer();
                return new Span<byte>(bytePtr, count);
            }
        }

        object UnpackNodeSchema(BinaryReader br, JsonSchema currentSchema)
        {
            switch (currentSchema.Type)
            {
                case JsonObjectType.Object:
                    _logger.LogDebug("Unpacking JSON Object schema: {SchemaTitle}", currentSchema.Title ?? "No Title");
                    var obj = new Dictionary<string, object>();
                    foreach (var property in currentSchema.Properties)
                    {
                        _logger.LogDebug("Unpacking property: {PropertyName}", property.Key);
                        // Recursively unpack each property from the current stream position.
                        var unpackedValue = UnpackNodeSchema(br, property.Value);
                        obj[property.Key] = unpackedValue;
                    }
                    return obj;

                case JsonObjectType.Array:
                    _logger.LogDebug("Unpacking JSON Array schema: {SchemaTitle}", currentSchema.Title ?? "No Title");
                    var itemSchema = currentSchema.Items?.FirstOrDefault();
                    if (itemSchema == null || currentSchema.Items.Count > 1)
                    {
                        _logger.LogError("Unpacking error: Array schema with multiple item schemas is not supported.");
                        throw new InvalidOperationException("Array schema with multiple item schemas is not supported.");
                    }
                    // Read pointer value and array length from the stream.
                    long arrayPtrVal = br.ReadInt64();
                    int arrayLen = br.ReadInt32();

                    var array = new List<object>();

                    int objectSize = GetPackedSizeOfSchema(itemSchema);
                    // Copy the packed array data into a buffer.
                    var arraySpan = ReadNBytesFromPtr(new IntPtr(arrayPtrVal), arrayLen * objectSize);
                    unsafe
                    {
                        fixed (byte* arrayPtr = arraySpan)
                        {
                            using (var ms = new UnmanagedMemoryStream(arrayPtr, arraySpan.Length))
                            {
                                _logger.LogDebug("Unpacking array of length {ArrayLength} with item schema: {ItemSchemaTitle}", arrayLen, itemSchema.Title ?? "No Title");
                                using (var itemReader = new BinaryReader(ms))
                                {
                                    for (int i = 0; i < arrayLen; i++)
                                    {
                                        _logger.LogDebug("Unpacking item {Index} of array", i);
                                        var item = UnpackNodeSchema(itemReader, itemSchema);
                                        array.Add(item);
                                    }
                                }
                            }
                        }
                    }
                    return array;

                case JsonObjectType.String:
                    _logger.LogDebug("Unpacking JSON String schema: {SchemaTitle}", currentSchema.Title ?? "No Title");
                    long strPtrVal = br.ReadInt64();
                    int strLen = br.ReadInt32();
                    return Marshal.PtrToStringAnsi(new IntPtr(strPtrVal), strLen) ?? string.Empty;

                case JsonObjectType.Integer:
                    _logger.LogDebug("Unpacking JSON Integer schema: {SchemaTitle}", currentSchema.Title ?? "No Title");
                    return br.ReadInt64();

                case JsonObjectType.Number:
                    _logger.LogDebug("Unpacking JSON Number schema: {SchemaTitle}", currentSchema.Title ?? "No Title");
                    return br.ReadDouble();

                case JsonObjectType.Boolean:
                    _logger.LogDebug("Unpacking JSON Boolean schema: {SchemaTitle}", currentSchema.Title ?? "No Title");
                    return br.ReadByte() == 1;

                case JsonObjectType.Null:
                    _logger.LogDebug("Unpacking JSON Null schema: {SchemaTitle}", currentSchema.Title ?? "No Title");
                    return null;

                default:
                    _logger.LogWarning("Unhandled JSON schema type: {SchemaType}", currentSchema.Type);
                    throw new InvalidOperationException($"Unhandled JSON schema type: {currentSchema.Type}");
            }
        }

        string UnpackNodeIntoString(ReadOnlySpan<byte> stream, JsonSchema schema)
        {
            Stream memStream;
            object unpackedValue;
            unsafe
            {
                fixed (byte* streamPtr = stream)
                {
                    memStream = new UnmanagedMemoryStream(streamPtr, stream.Length);
                    using var br = new BinaryReader(memStream);
                    unpackedValue = UnpackNodeSchema(br, schema);
                }
            }
            return JsonSerializer.Serialize(unpackedValue);
        }

        public string UnpackDocument(Span<byte> packedData, string name)
        {
            var schema = _schema.TryGetValue(name, out var sch) ? sch : null;
            try
            {
                _logger.LogDebug("Unpacking JSON document with schema: {SchemaTitle}", schema?.Title ?? "No Schema");
                if (schema == null)
                {
                    // _logger.LogWarning("No schema provided, unpacking JSON document in schema-agnostic mode.");
                    throw new InvalidOperationException("No schema provided for unpacking. Cannot proceed without a valid schema.");
                }
                else
                {
                    return UnpackNodeIntoString(packedData, schema);
                }
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to unpack JSON document: {Message}", ex.Message);
                throw new InvalidOperationException("Failed to unpack JSON document.", ex);
            }
        }

        int GetPackedSizeOfSchema(JsonSchema schema)
        {
            switch (schema.Type)
            {
                case JsonObjectType.Object:
                    int sum = 0;
                    foreach (var property in schema.Properties)
                    {
                        // Recursively calculate size for each property
                        sum += GetPackedSizeOfSchema(property.Value);
                    }
                    return sum;
                case JsonObjectType.Array:
                    return sizeof(long) + sizeof(int);
                case JsonObjectType.String:
                    return sizeof(long) + sizeof(int); // Pointer + length
                case JsonObjectType.Integer:
                    return sizeof(long);
                case JsonObjectType.Number:
                    return sizeof(double);
                case JsonObjectType.Boolean:
                    return 1; // Single byte for boolean
                case JsonObjectType.Null:
                    return 0; // Null has no size
                default:
                    _logger.LogError("Unsupported schema type: {SchemaType}", schema.Type);
                    throw new InvalidOperationException($"Unsupported schema type: {schema.Type}");
            }
        }


        public Span<byte> PackDocument(JsonDocument document, JsonSchema? _schema)
        {
            try
            {
                using var stream = new MemoryStream();
                var root = document.RootElement;
                _logger.LogDebug("Packing JSON document with root kind: {ValueKind}", root.ValueKind);
                if (_schema == null)
                {
                    _logger.LogWarning("No schema provided, packing JSON document in schema-agnostic mode. For {}", root.GetRawText());
                }
                if (_schema != null) PackNodeSchema(root, stream, _schema); else PackNode(root, stream);
                return stream.GetBuffer().AsSpan(0, (int)stream.Length);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to pack JSON document: {Message}", ex.Message);
                throw new InvalidOperationException("Failed to pack JSON document.", ex);
            }
        }

        public async void LoadSchemasFromFile(string filePath)
        {
            using var fs = File.OpenRead(filePath);
            using var document = await JsonDocument.ParseAsync(fs);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                _logger.LogError("Expected a JSON object for schemas.");
                throw new InvalidOperationException("Invalid JSON schema file: root is not an object.");
            }

            foreach (var property in root.EnumerateObject())
            {
                try
                {
                    var schema = await JsonSchema.FromJsonAsync(property.Value.GetRawText());
                    _schema[property.Name] = schema;
                    _logger.LogDebug("Loaded schema for target: {target}", property.Name);
                }
                catch (Exception ex)
                {
                    _logger.LogError(ex, "Failed to load schema for target: {target}", property.Name);
                }
            }
        }

        public Span<byte> PackDocumentFor(string target, JsonDocument document)
        {
            return PackDocument(document, _schema.TryGetValue(target, out var schema) ? schema : null);
        }
    }
}