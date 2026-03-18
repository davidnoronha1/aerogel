using System.Runtime.InteropServices;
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
            public required string Name { get; set; }
            public required string InputType { get; set; }
            public required string OutputType { get; set; }
            public required AerogelFunctionDelegate Delegate { get; set; }
        }

        public List<AerogelFunction> ExportedFunctions { get; } = new();
        string _dllPath;
        ILogger _logger;
        private List<IntPtr> _danglingNativePtrs = [];
        private bool _usingProtobufs = true;
        public NativeCapability(FileInfo dllFile, ILogger _logger)
        {
            this._logger = _logger ?? throw new ArgumentNullException(nameof(_logger));
            _dllPath = dllFile.FullName;

            if (dllFile == null) throw new ArgumentNullException(nameof(dllFile));
            if (!dllFile.Exists) throw new FileNotFoundException("DLL file not found", dllFile.FullName);

            _logger.LogInformation("Loading native library from {DllPath}", _dllPath);
            if (!NativeLibrary.TryLoad(dllFile.FullName, out _dllHandle))
                throw new Exception($"Failed to load native library: {dllFile.FullName}");

            if (_usingProtobufs)
            {
                if (!NativeLibrary.TryGetExport(_dllHandle, "__aerogel_export_functions", out IntPtr fnPtr)) {
                    throw new Exception("Function '__aerogel_export_functions' not found in native library.");
                }

                _logger.LogInformation("Using protobuf-based export function definitions from native library. {}", fnPtr);
                var exportDelegate = Marshal.GetDelegateForFunctionPointer<AerogelExportFunctionsDelegate>(fnPtr);
                IntPtr defsPtr = exportDelegate();

                if (defsPtr == IntPtr.Zero)
                    throw new Exception("Received null pointer for function definitions from native library.");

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

            PrintLoadedFunctions();
            // TestPacking();
        }

        internal static Span<byte> ReadNBytesFromPtr(IntPtr ptr, int count)
        {
            unsafe
            {
                byte* bytePtr = (byte*)ptr.ToPointer();
                return new Span<byte>(bytePtr, count);
            }
        }

        void PrintLoadedFunctions()
        {
            Console.WriteLine($"Loaded {ExportedFunctions.Count} Functions From {_dllPath}:");
            foreach (var func in ExportedFunctions)
            {
                Console.WriteLine($"- {func.Name} (Input: {func.InputType}, Output: {func.OutputType})");
            }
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

            return Convert.ToBase64String(ReadNBytesFromPtr(outputPtr, (int)outputLen));

            // NativeLibrary.Free(outputPtr); // Assuming the native function allocates memory for output
        }

        public AerogelFunction? GetFunction(string name)
        {
            return ExportedFunctions.Find(f => f.Name == name);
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