using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Logging;

namespace Aerogel
{
    public class NativeCapability : IDisposable
    {
        private IntPtr _dllHandle;

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        public delegate void AerogelFunctionDelegate(
            IntPtr input, uint inputLen,
            out IntPtr output, out uint outputLen);

        [StructLayout(LayoutKind.Sequential)]
        private struct AerogelFnDef
        {
            public IntPtr funcPtr;
            public IntPtr name;
            public IntPtr inputType;
            public IntPtr outputType;
        }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate IntPtr AerogelExportFunctionsDelegate();

        public class AerogelFunction
        {
            public string Name { get; set; }
            public string InputType { get; set; }
            public string OutputType { get; set; }
            public AerogelFunctionDelegate Delegate { get; set; }
        }

        public List<AerogelFunction> ExportedFunctions { get; } = new();
        AerogelFunctionDelegate? _messageHandler;
        string _dllPath;
        ILogger _logger;
        private List<IntPtr> _danglingNativePtrs = [];
        JSONPacker _packer;
        private bool _usingProtobufs = false;
        public NativeCapability(FileInfo dllFile, ILogger _logger)
        {
            this._logger = _logger ?? throw new ArgumentNullException(nameof(_logger));
            _dllPath = dllFile.FullName;

            _packer = new JSONPacker(new Dictionary<string, NJsonSchema.JsonSchema?>(), _logger);
            try {
                var schemaFile = Path.Combine(dllFile.Directory.FullName, "schemas.json");
                if (File.Exists(schemaFile))
                {
                    _packer.LoadSchemasFromFile(schemaFile);
                    _usingProtobufs = true;
                }
                else
                {
                    _logger.LogWarning("Schema file not found at {SchemaFile} -> NOT USING PROTOBUF", schemaFile);
                }
            } catch (Exception ex) {
                _logger.LogError(ex, "Failed to load JSON schemas");
            }

            if (dllFile == null) throw new ArgumentNullException(nameof(dllFile));
            if (!dllFile.Exists) throw new FileNotFoundException("DLL file not found", dllFile.FullName);

            if (!NativeLibrary.TryLoad(dllFile.FullName, out _dllHandle))
                throw new Exception($"Failed to load native library: {dllFile.FullName}");

            if (_usingProtobufs)
            {
                if (!NativeLibrary.TryGetExport(_dllHandle, "__aerogel_export_functions", out IntPtr fnPtr))
                    throw new Exception("Function '__aerogel_export_functions' not found in native library.");

                var exportDelegate = Marshal.GetDelegateForFunctionPointer<AerogelExportFunctionsDelegate>(fnPtr);
                IntPtr defsPtr = exportDelegate();

                int index = 0;
                int structSize = Marshal.SizeOf<AerogelFnDef>();

                while (true)
                {
                    IntPtr currentPtr = IntPtr.Add(defsPtr, index * structSize);
                    AerogelFnDef def = Marshal.PtrToStructure<AerogelFnDef>(currentPtr);

                    if (def.name == IntPtr.Zero)
                        break;

                    var func = new AerogelFunction
                    {
                        Name = Marshal.PtrToStringAnsi(def.name),
                        InputType = Marshal.PtrToStringAnsi(def.inputType),
                        OutputType = Marshal.PtrToStringAnsi(def.outputType),
                        Delegate = Marshal.GetDelegateForFunctionPointer<AerogelFunctionDelegate>(def.funcPtr)
                    };

                    ExportedFunctions.Add(func);
                    index++;
                }
            }

            if (!NativeLibrary.TryGetExport(_dllHandle, "__aerogel_message_handler", out IntPtr msgHandlerPtr))
                _logger.LogWarning("Function '__aerogel_message_handler' not found in native library. -> NOT USING MESSAGE HANDLER");
            else
                _messageHandler = Marshal.GetDelegateForFunctionPointer<AerogelFunctionDelegate>(msgHandlerPtr);
            PrintLoadedFunctions();
            // TestPacking();
        }

        void PrintLoadedFunctions()
        {
            Console.WriteLine($"Loaded Functions From {_dllPath}:");
            foreach (var func in ExportedFunctions)
            {
                Console.WriteLine($"- {func.Name} (Input: {func.InputType}, Output: {func.OutputType})");
            }
        }

        public string PassMessage(string input)
        {
            if (_messageHandler == null)
                return "{ __error: 'No message handler available' }";

            IntPtr inputPtr = Marshal.StringToHGlobalAnsi(input);
            IntPtr outputPtr;
            uint outputLen;

            // Can't make this without allocation cuz of UTF16 ;-;
            _messageHandler(inputPtr, (uint)input.Length, out outputPtr, out outputLen);

            if (outputLen == 0 || outputPtr == IntPtr.Zero)
            {
                _logger.LogWarning("Message handler returned no output (zero length output) or null pointer.");
                Marshal.FreeHGlobal(inputPtr);
                return "{ __error: 'No output from native message handler' }";
            }

            _danglingNativePtrs.Add(outputPtr); // Keep track of the output pointer to avoid memory leaks
            string result = Marshal.PtrToStringAnsi(outputPtr, (int)outputLen);
            Marshal.FreeHGlobal(inputPtr);
            // NativeLibrary.Free(outputPtr); // Assuming the native function allocates memory for output

            return result;
        }

        public string CallByteFn(string name, Span<byte> input)
        {
            _logger.LogDebug("Calling CallByteFn for function '{Name}' with input length: {InputLength}", name, input.Length);
            var func = GetFunction(name);
            if (func == null)
            {
                _logger.LogError("Function '{Name}' not found in native library.", name);
                throw new Exception($"Function '{name}' not found in native library.");
            }

            IntPtr outputPtr;
            uint outputLen;

            

            unsafe {
                fixed (byte* inputPtr = input)
                {
                    func.Delegate((IntPtr)inputPtr, (uint)input.Length, out outputPtr, out outputLen);
                }
            }

            if (outputLen == 0 || outputPtr == IntPtr.Zero)
            {
                _logger.LogWarning("Function '{Name}' returned no output (zero length output) or null pointer.", name);
                return "{ __error: 'No output from native function' }";
                // return;
            }

            _danglingNativePtrs.Add(outputPtr); // Keep track of the output pointer to avoid memory leaks

            return Convert.ToBase64String(JSONPacker.ReadNBytesFromPtr(outputPtr, (int)outputLen));

            // NativeLibrary.Free(outputPtr); // Assuming the native function allocates memory for output
        }

        public AerogelFunction? GetFunction(string name)
        {
            return ExportedFunctions.Find(f => f.Name == name);
        }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        public delegate void FastByteFnDelegate(IntPtr input, uint inputLen, out IntPtr output, out uint outputLen);

        public string FastByteFnCall(string name, JsonDocument document)
        {
            _logger.LogDebug("Calling FastByteFnCall for function '{Name}' with document: {Document}", name, document.RootElement.GetRawText());
            FastByteFnDelegate fnPtr;
            try
            {

                fnPtr = Marshal.GetDelegateForFunctionPointer<FastByteFnDelegate>(NativeLibrary.GetExport(_dllHandle, name));
            } catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to get function pointer for '{Name}'", name);
                throw new Exception($"Function '{name}' not found in native library.", ex);
            }
            Span<byte> packed = _packer.PackDocumentFor(name, document);
            IntPtr outputPtr;
            uint outputLen;
            unsafe
            {
                fixed (byte* packedPtr = packed)
                {
                    fnPtr((IntPtr)packedPtr, (uint)packed.Length, out outputPtr, out outputLen);
                }
            }
            _danglingNativePtrs.Add(outputPtr);
            if (outputLen == 0 || outputPtr == IntPtr.Zero)
            {
                _logger.LogWarning("Function '{Name}' returned no output (zero length output) or null pointer.", name);
                return ("{ __error: 'No output from native function' }");
            }
            return JSONPacker.ReadNBytesFromPtr(outputPtr, (int)outputLen).ToString();
        }

        public string FastFnCall(string name, JsonDocument document)
        {
            _logger.LogDebug("Calling FastFnCall for function '{Name}' with document: {Document}", name, document.RootElement.GetRawText());
            FastByteFnDelegate fnPtr;
            try
            {
                fnPtr = Marshal.GetDelegateForFunctionPointer<FastByteFnDelegate>(NativeLibrary.GetExport(_dllHandle, name));
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to get function pointer for '{Name}'", name);
                throw new Exception($"Function '{name}' not found in native library.", ex);
            }
            byte[] packed = _packer.PackDocumentFor(name, document).ToArray();
            _logger.LogDebug("Packed document for function '{Name}': {Packed}", name, BitConverter.ToString(packed).Replace("-", " "));

            IntPtr outputPtr;
            uint outputLen = 0;

            unsafe {
                fixed (byte* packedPtr = packed)
                {
                    fnPtr((IntPtr)packedPtr, (uint)packed.Length, out  outputPtr, out outputLen);
                }
            }
            // _logger.LogDebug("Unpacked output for function '{Name}': OutputPtr={OutputPtr}, OutputLen={OutputLen}", name, (long)outputPtr, outputLen);
            _danglingNativePtrs.Add(outputPtr); // Keep track of the output pointer to avoid memory leaks

            if (outputLen == 0 || outputPtr == IntPtr.Zero)
            {
                _logger.LogWarning("Function '{Name}' returned no output (zero length output) or null pointer. (OutputPtr={OutputPtr}, OutputLen={OutputLen})", name, (long)outputPtr, outputLen);
                return "{ __error: 'No output from native function' }";
            }

            var outputSpan = JSONPacker.ReadNBytesFromPtr(outputPtr, (int)outputLen);
            // _logger.LogDebug("Unpacked output for function '{Name}': {Output}", name, BitConverter.ToString(outputSpan.ToArray()).Replace("-", " "));
            string jsonOutput = _packer.UnpackDocument(outputSpan, name + "_ret");

            _logger.LogDebug("Unpacked JSON output for function '{Name}': {JsonOutput}", name, jsonOutput);
            return jsonOutput;
        }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate void FreePtrDelegate(IntPtr input);

        public void Dispose()
        {

            FreePtrDelegate freePtrFn;
            if (!NativeLibrary.TryGetExport(_dllHandle, "__aerogel_free_ptr", out IntPtr freePtr))
			{
                _logger.LogDebug("No export for __aerogel_free_ptr -> Skipping cleanup");
                return;
			} else
			{
                freePtrFn = Marshal.GetDelegateForFunctionPointer<FreePtrDelegate>(freePtr);
			}

            try
            {
                // var freePtrFn = Marshal.GetDelegateForFunctionPointer<FreePtrDelegate>(NativeLibrary.GetExport(_dllHandle, "__aerogel_free_ptr"));

                foreach (var ptr in _danglingNativePtrs)
                {
                    if (ptr != IntPtr.Zero)
                    {
                        try
                        {
                            freePtrFn(ptr);
                        }
                        catch (Exception ex)
                        {
                            _logger.LogError(ex, "Failed to free native pointer.");
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Error during native pointer cleanup.");
            }

            if (_dllHandle != IntPtr.Zero)
            {
                NativeLibrary.Free(_dllHandle);
                _dllHandle = IntPtr.Zero;
            }
        }
    }
}