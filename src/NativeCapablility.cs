using System.Runtime.InteropServices;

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
            // Exactly one of these is set: sync functions call Delegate and reply
            // immediately; async functions call AsyncDelegate and reply later, via
            // NativeCapability.AsyncResultReceived, keyed by the token passed in.
            public AerogelFunctionDelegate? Delegate { get; set; }
            public AerogelAsyncFunctionDelegate? AsyncDelegate { get; set; }
            public bool IsAsync => AsyncDelegate != null;
        }

        // --- flat-arena message descriptors ------------------------------------------
        //
        // Mirrors ag_field / ag_msg in runtime/aerogel.h. The native library emits these
        // with offsetof(), so the C compiler is the authority on layout and neither the
        // host nor the browser ever models C padding rules. This is what replaces the
        // protoc / protobufjs-cli codegen step: the schema ships at runtime.

        [StructLayout(LayoutKind.Sequential)]
        private struct AgField
        {
            public IntPtr name;
            public byte type;
            public byte elemType;
            public uint offset;
            public IntPtr msg;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct AgMsg
        {
            public IntPtr name;
            public uint size;
            public uint align;
            public uint nFields;
            public IntPtr fields;
        }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate IntPtr AerogelExportMessagesDelegate();

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate void AerogelSetHostDelegate(IntPtr hostApi);

        public sealed class MessageField
        {
            public required string Name { get; init; }
            public required byte Type { get; init; }
            public required byte ElemType { get; init; }
            public required uint Offset { get; init; }
            public string? Msg { get; init; }
        }

        public sealed class MessageDef
        {
            public required string Name { get; init; }
            public required uint Size { get; init; }
            public required uint Align { get; init; }
            public required List<MessageField> Fields { get; init; }
        }

        public List<MessageDef> Messages { get; } = new();

        // --- async functions -------------------------------------------------------------
        //
        // Declared by the native library via AEROGEL_EXPORT_ASYNC/AEROGEL_EXPORTA_ASYNC in
        // its exported.h (see runtime/aerogel_export.h) — not hardcoded here. An async
        // function's call ABI is (input, inputLen, token) -> void; it replies later, on any
        // thread, via the async_result host callback, rather than returning synchronously.

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        public delegate void AerogelAsyncFunctionDelegate(IntPtr input, uint inputLen, uint token);

        [StructLayout(LayoutKind.Sequential)]
        private struct AerogelAsyncFnDef
        {
            public IntPtr funcPtr;
            public IntPtr name;
            public IntPtr inputType;
            public IntPtr outputType;
        }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate IntPtr AerogelExportAsyncFunctionsDelegate();

        public List<AerogelFunction> ExportedFunctions { get; } = new();
        string _dllPath;
        ILogger _logger;
        private List<IntPtr> _danglingNativePtrs = [];
        private bool _usingProtobufs = true;
        public NativeCapability(FileInfo dllFile, ILogger logger)
        {
            this._logger = logger ?? throw new ArgumentNullException(nameof(logger));
            _dllPath = dllFile.FullName;

            if (dllFile == null) throw new ArgumentNullException(nameof(dllFile));
            if (!dllFile.Exists) throw new FileNotFoundException("DLL file not found", dllFile.FullName);

            _logger.LogInformation("Loading native library from ", _dllPath);
            if (!NativeLibrary.TryLoad(dllFile.FullName, out _dllHandle))
                throw new Exception($"Failed to load native library: {dllFile.FullName}");

            if (_usingProtobufs)
            {
                if (!NativeLibrary.TryGetExport(_dllHandle, "__aerogel_export_functions", out IntPtr fnPtr)) {
                    throw new Exception("Function '__aerogel_export_functions' not found in native library.");
                }

                _logger.LogInformation("Reading exported function table from native library.");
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

            LoadMessageDescriptors();
            LoadAsyncFunctions();
            PrintLoadedFunctions();
        }

        /// <summary>
        /// Reads the async function table a library declares via AEROGEL_EXPORT_ASYNC /
        /// AEROGEL_EXPORTA_ASYNC in its exported.h, merging entries into the same
        /// ExportedFunctions list used for sync calls (one fnId space, one manifest) — each
        /// entry just carries an AsyncDelegate instead of a Delegate. Absent entirely on
        /// libraries with no async functions (every current one except diskspace) —
        /// aerogel_export.h always emits the export function, just with an empty table, so
        /// this is unconditional once the export itself exists.
        /// </summary>
        private void LoadAsyncFunctions()
        {
            if (!NativeLibrary.TryGetExport(_dllHandle, "__aerogel_export_async_functions", out IntPtr fnPtr))
                return;

            var exportDelegate = Marshal.GetDelegateForFunctionPointer<AerogelExportAsyncFunctionsDelegate>(fnPtr);
            IntPtr defsPtr = exportDelegate();
            if (defsPtr == IntPtr.Zero) return;

            int structSize = Marshal.SizeOf<AerogelAsyncFnDef>();
            for (int index = 0; ; index++)
            {
                var def = Marshal.PtrToStructure<AerogelAsyncFnDef>(IntPtr.Add(defsPtr, index * structSize));
                if (def.name == IntPtr.Zero) break;

                ExportedFunctions.Add(new AerogelFunction
                {
                    Name = Marshal.PtrToStringAnsi(def.name) ?? "?",
                    InputType = Marshal.PtrToStringAnsi(def.inputType) ?? "void",
                    OutputType = Marshal.PtrToStringAnsi(def.outputType) ?? "?",
                    AsyncDelegate = Marshal.GetDelegateForFunctionPointer<AerogelAsyncFunctionDelegate>(def.funcPtr),
                });
            }
        }

        /// <summary>
        /// Reads the message descriptor table, if the library publishes one. Libraries still
        /// using protobuf-c simply don't export this and get an empty list — the bridge only
        /// moves bytes, so both formats coexist over one transport.
        /// </summary>
        private void LoadMessageDescriptors()
        {
            if (!NativeLibrary.TryGetExport(_dllHandle, "__aerogel_export_messages", out IntPtr fnPtr))
            {
                _logger.LogInformation("Library publishes no message schema (protobuf-style library).");
                return;
            }

            var listPtr = Marshal.GetDelegateForFunctionPointer<AerogelExportMessagesDelegate>(fnPtr)();
            if (listPtr == IntPtr.Zero) return;

            // Two passes: collect the ag_msg pointers, then resolve nested/element message
            // references by pointer identity so fields can name their target.
            var msgPtrs = new List<IntPtr>();
            for (int i = 0; ; i++)
            {
                var p = Marshal.ReadIntPtr(listPtr, i * IntPtr.Size);
                if (p == IntPtr.Zero) break;
                msgPtrs.Add(p);
            }

            var nameByPtr = new Dictionary<IntPtr, string>();
            foreach (var p in msgPtrs)
                nameByPtr[p] = Marshal.PtrToStringAnsi(Marshal.PtrToStructure<AgMsg>(p).name) ?? "?";

            int fieldSize = Marshal.SizeOf<AgField>();
            foreach (var p in msgPtrs)
            {
                var m = Marshal.PtrToStructure<AgMsg>(p);
                var fields = new List<MessageField>((int)m.nFields);
                for (int i = 0; i < m.nFields; i++)
                {
                    var f = Marshal.PtrToStructure<AgField>(IntPtr.Add(m.fields, i * fieldSize));
                    fields.Add(new MessageField
                    {
                        Name = Marshal.PtrToStringAnsi(f.name) ?? "?",
                        Type = f.type,
                        ElemType = f.elemType,
                        Offset = f.offset,
                        Msg = f.msg != IntPtr.Zero && nameByPtr.TryGetValue(f.msg, out var n) ? n : null,
                    });
                }

                Messages.Add(new MessageDef
                {
                    Name = nameByPtr[p],
                    Size = m.size,
                    Align = m.align,
                    Fields = fields,
                });
            }

            _logger.LogInformation($"Loaded {Messages.Count} message descriptors from {_dllPath}");
        }

        // Kept alive for the process lifetime: the native side stores this pointer.
        private IntPtr _hostApiBlock = IntPtr.Zero;

        /// <summary>
        /// Hands the library its callback table, so native code can publish bulk buffers as
        /// blob handles (ag_blob in runtime/aerogel.h) instead of inlining them in a message.
        /// </summary>
        public unsafe void InstallHostApi(
            delegate* unmanaged[Cdecl]<IntPtr, uint, IntPtr, int, ulong> publishBlob,
            delegate* unmanaged[Cdecl]<IntPtr, IntPtr, uint, void> sendMessage,
            delegate* unmanaged[Cdecl]<uint, IntPtr, uint, void> asyncResult)
        {
            if (!NativeLibrary.TryGetExport(_dllHandle, "__aerogel_set_host", out IntPtr setHost))
                return;

            // Layout must match aerogel_host_api in runtime/aerogel.h exactly: publish_blob,
            // send_message, async_result, in that order, all plain function pointers.
            _hostApiBlock = Marshal.AllocHGlobal(IntPtr.Size * 3);
            Marshal.WriteIntPtr(_hostApiBlock, 0, (IntPtr)publishBlob);
            Marshal.WriteIntPtr(_hostApiBlock, IntPtr.Size, (IntPtr)sendMessage);
            Marshal.WriteIntPtr(_hostApiBlock, IntPtr.Size * 2, (IntPtr)asyncResult);
            Marshal.GetDelegateForFunctionPointer<AerogelSetHostDelegate>(setHost)(_hostApiBlock);
            _logger.LogInformation("Installed host API (blob publishing, message send, async results) into native library.");
        }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate void OnMessageDelegate(IntPtr topic, IntPtr data, uint len);

        private OnMessageDelegate? _onMessage;
        private bool _onMessageResolved;

        /// <summary>
        /// Delivers a JS -> native message to the library's optional __aerogel_on_message
        /// export. Returns false (silently) if the library never declared one — most don't,
        /// and that's a normal, supported choice, not an error.
        /// </summary>
        public bool TrySendMessageToNative(string topic, ReadOnlySpan<byte> data)
        {
            if (!_onMessageResolved)
            {
                _onMessageResolved = true;
                if (NativeLibrary.TryGetExport(_dllHandle, "__aerogel_on_message", out IntPtr fp))
                    _onMessage = Marshal.GetDelegateForFunctionPointer<OnMessageDelegate>(fp);
            }
            if (_onMessage == null) return false;

            var topicBytes = System.Text.Encoding.UTF8.GetBytes(topic + "\0");
            unsafe
            {
                fixed (byte* topicPtr = topicBytes)
                fixed (byte* dataPtr = data)
                {
                    _onMessage((IntPtr)topicPtr, (IntPtr)dataPtr, (uint)data.Length);
                }
            }
            return true;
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
            _logger.LogDebug($"Calling CallByteFn for function '{name}' with input length: {input.Length}");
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

        /// <summary>
        /// Invokes a native function and hands back the raw (ptr, len) it allocated, without
        /// copying. The caller owns the pointer and MUST pass it to <see cref="FreeOutput"/>
        /// once the bytes have been consumed.
        ///
        /// This is the path the WebSocket bridge uses. Unlike <see cref="CallByteFn"/> it does
        /// no base64 conversion and does not park the pointer on <c>_danglingNativePtrs</c> —
        /// that list only ever grew, so every call through the CDP path leaked until Dispose().
        /// </summary>
        public (IntPtr Ptr, uint Len) CallRaw(string name, ReadOnlySpan<byte> input)
        {
            var func = GetFunction(name)
                ?? throw new Exception($"Function '{name}' not found in native library.");
            if (func.Delegate == null)
                throw new Exception($"'{name}' is an async function (see IsAsync) — call it through the bridge's normal dispatch, not CallRaw.");

            IntPtr outputPtr;
            uint outputLen;

            unsafe
            {
                fixed (byte* inputPtr = input)
                {
                    // A null input pointer is fine for AEROGEL_EXPORTA (no-input) functions —
                    // their glue never dereferences inputData.
                    func.Delegate((IntPtr)inputPtr, (uint)input.Length, out outputPtr, out outputLen);
                }
            }

            if (outputPtr == IntPtr.Zero) outputLen = 0;
            return (outputPtr, outputLen);
        }

        /// <summary>
        /// Copies a native result into managed memory and frees it immediately.
        /// </summary>
        public byte[] CallBytes(string name, ReadOnlySpan<byte> input)
        {
            var (ptr, len) = CallRaw(name, input);
            if (ptr == IntPtr.Zero) return Array.Empty<byte>();
            try
            {
                // len == 0 still has to be freed: the glue does an unconditional
                // malloc(*outputDataSize), and malloc(0) returns a non-null pointer on
                // glibc. Zero-length results are routine under proto3 — an all-defaults
                // message like op_result{ok:false, error:""} encodes to nothing — so
                // returning early here would leak on every plain failure.
                if (len == 0) return Array.Empty<byte>();

                var managed = new byte[len];
                Marshal.Copy(ptr, managed, 0, (int)len);
                return managed;
            }
            finally
            {
                FreeOutput(ptr);
            }
        }

        private FreePtrDelegate? _freePtr;
        private bool _freePtrResolved;
        private bool _warnedNoFreePtr;

        /// <summary>
        /// Releases a buffer allocated by a native function. No-op (with a one-time warning)
        /// if the library does not export <c>__aerogel_free_ptr</c> — calling the host's own
        /// free() on a pointer from another CRT is not safe on Windows.
        /// </summary>
        public void FreeOutput(IntPtr ptr)
        {
            if (ptr == IntPtr.Zero) return;

            if (!_freePtrResolved)
            {
                _freePtrResolved = true;
                if (NativeLibrary.TryGetExport(_dllHandle, "__aerogel_free_ptr", out IntPtr fp))
                    _freePtr = Marshal.GetDelegateForFunctionPointer<FreePtrDelegate>(fp);
            }

            if (_freePtr == null)
            {
                if (!_warnedNoFreePtr)
                {
                    _warnedNoFreePtr = true;
                    _logger.LogWarning(
                        "Native library does not export '__aerogel_free_ptr'; call results will leak. Rebuild against the current native.h.");
                }
                return;
            }

            try { _freePtr(ptr); }
            catch (Exception ex) { _logger.LogError(ex, "Failed to free native pointer."); }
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