// Windows OS-integration hooks. Written against public Win32/COM APIs but not
// compiled or run anywhere in this session (no Windows toolchain available) —
// see the plan's named verification gap. This file in particular (COM,
// called from C rather than C++, so every method call goes through explicit
// vtable indirection — `obj->lpVtbl->Method(obj, ...)` — rather than the more
// familiar `obj->Method(...)`) is the least-verifiable code in this demo;
// treat it as a first draft to compile-fix on real Windows hardware, not as
// trusted-correct.
#define COBJMACROS // enables the obj->lpVtbl->Method(obj, ...) macros below in C
#define WIN32_LEAN_AND_MEAN

#include "platform_hooks.h"

#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <stdio.h>
#include <string.h>

static char g_error_scratch[512];
static char g_pick_folder_scratch[4096];

static bool utf8_to_wide(const char *utf8, wchar_t *out, int out_count) {
    return MultiByteToWideChar(CP_UTF8, 0, utf8, -1, out, out_count) > 0;
}

static bool wide_to_utf8(const wchar_t *wide, char *out, int out_count) {
    return WideCharToMultiByte(CP_UTF8, 0, wide, -1, out, out_count, NULL, NULL) > 0;
}

static const char *hresult_error(HRESULT hr) {
    snprintf(g_error_scratch, sizeof(g_error_scratch), "Windows error 0x%08lX", (unsigned long)hr);
    return g_error_scratch;
}

// ---------------------------------------------------------------------------
// reveal
// ---------------------------------------------------------------------------

bool platform_reveal_in_file_manager(const char *path, const char **out_error) {
    wchar_t wpath[MAX_PATH];
    if (!utf8_to_wide(path, wpath, MAX_PATH)) {
        *out_error = "Path could not be converted to UTF-16";
        return false;
    }

    wchar_t args[MAX_PATH + 16];
    // /select, takes no space after the comma; explorer.exe's own argument
    // parsing (not CreateProcess's) then treats the rest of the string as the
    // path — no additional quoting needed for the common case, but a path
    // containing a literal `"` is a known rough edge of explorer's parser
    // that this doesn't attempt to work around.
    if (swprintf(args, MAX_PATH + 16, L"/select,%ls", wpath) < 0) {
        *out_error = "Path too long";
        return false;
    }

    HINSTANCE result = ShellExecuteW(NULL, L"open", L"explorer.exe", args, NULL, SW_SHOWNORMAL);
    if ((INT_PTR)result <= 32) {
        *out_error = "ShellExecuteW(explorer.exe) failed";
        return false;
    }
    return true;
}

bool platform_open_with_default_app(const char *path, const char **out_error) {
    wchar_t wpath[MAX_PATH];
    if (!utf8_to_wide(path, wpath, MAX_PATH)) {
        *out_error = "Path could not be converted to UTF-16";
        return false;
    }
    HINSTANCE result = ShellExecuteW(NULL, L"open", wpath, NULL, NULL, SW_SHOWNORMAL);
    if ((INT_PTR)result <= 32) {
        *out_error = "ShellExecuteW failed";
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// move_to_trash — IFileOperation with FOF_ALLOWUNDO, the modern replacement
// for the deprecated SHFileOperation/FOF_ALLOWUNDO combo.
// ---------------------------------------------------------------------------

bool platform_move_to_trash(const char *path, const char **out_error) {
    wchar_t wpath[MAX_PATH];
    if (!utf8_to_wide(path, wpath, MAX_PATH)) {
        *out_error = "Path could not be converted to UTF-16";
        return false;
    }

    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    bool co_initialized = SUCCEEDED(hr) || hr == RPC_E_CHANGED_MODE;
    // RPC_E_CHANGED_MODE means COM is already initialized on this thread with
    // a different concurrency model by the host process — proceed without
    // calling CoUninitialize ourselves in that case (we didn't own the init).
    bool should_uninit = SUCCEEDED(hr);

    IFileOperation *pfo = NULL;
    IShellItem *psi = NULL;
    bool ok = false;

    if (!co_initialized) {
        *out_error = "COM initialization failed";
        goto cleanup;
    }

    hr = CoCreateInstance(&CLSID_FileOperation, NULL, CLSCTX_ALL, &IID_IFileOperation, (void **)&pfo);
    if (FAILED(hr)) {
        *out_error = hresult_error(hr);
        goto cleanup;
    }

    hr = pfo->lpVtbl->SetOperationFlags(pfo, FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT);
    if (FAILED(hr)) {
        *out_error = hresult_error(hr);
        goto cleanup;
    }

    hr = SHCreateItemFromParsingName(wpath, NULL, &IID_IShellItem, (void **)&psi);
    if (FAILED(hr)) {
        *out_error = hresult_error(hr);
        goto cleanup;
    }

    hr = pfo->lpVtbl->DeleteItem(pfo, psi, NULL);
    if (FAILED(hr)) {
        *out_error = hresult_error(hr);
        goto cleanup;
    }

    hr = pfo->lpVtbl->PerformOperations(pfo);
    if (FAILED(hr)) {
        *out_error = hresult_error(hr);
        goto cleanup;
    }

    ok = true;

cleanup:
    if (psi) psi->lpVtbl->Release(psi);
    if (pfo) pfo->lpVtbl->Release(pfo);
    if (should_uninit) CoUninitialize();
    return ok;
}

// ---------------------------------------------------------------------------
// pick_folder — IFileOpenDialog with FOS_PICKFOLDERS.
// ---------------------------------------------------------------------------

platform_pick_folder_status platform_pick_folder(const char **out_path, const char **out_error) {
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    bool co_initialized = SUCCEEDED(hr) || hr == RPC_E_CHANGED_MODE;
    bool should_uninit = SUCCEEDED(hr);

    IFileOpenDialog *dialog = NULL;
    IShellItem *item = NULL;
    PWSTR chosen = NULL;
    platform_pick_folder_status status = PLATFORM_PICK_FOLDER_ERROR;

    if (!co_initialized) {
        *out_error = "COM initialization failed";
        goto cleanup;
    }

    hr = CoCreateInstance(&CLSID_FileOpenDialog, NULL, CLSCTX_ALL, &IID_IFileOpenDialog, (void **)&dialog);
    if (FAILED(hr)) {
        *out_error = hresult_error(hr);
        goto cleanup;
    }

    FILEOPENDIALOGOPTIONS options;
    hr = dialog->lpVtbl->GetOptions(dialog, &options);
    if (SUCCEEDED(hr)) {
        dialog->lpVtbl->SetOptions(dialog, options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM);
    }

    hr = dialog->lpVtbl->Show(dialog, NULL);
    if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
        status = PLATFORM_PICK_FOLDER_CANCELLED;
        goto cleanup;
    }
    if (FAILED(hr)) {
        *out_error = hresult_error(hr);
        goto cleanup;
    }

    hr = dialog->lpVtbl->GetResult(dialog, &item);
    if (FAILED(hr)) {
        *out_error = hresult_error(hr);
        goto cleanup;
    }

    hr = item->lpVtbl->GetDisplayName(item, SIGDN_FILESYSPATH, &chosen);
    if (FAILED(hr) || !chosen) {
        *out_error = hresult_error(hr);
        goto cleanup;
    }

    if (!wide_to_utf8(chosen, g_pick_folder_scratch, (int)sizeof(g_pick_folder_scratch))) {
        *out_error = "Chosen path could not be converted to UTF-8";
        goto cleanup;
    }
    *out_path = g_pick_folder_scratch;
    status = PLATFORM_PICK_FOLDER_OK;

cleanup:
    if (chosen) CoTaskMemFree(chosen);
    if (item) item->lpVtbl->Release(item);
    if (dialog) dialog->lpVtbl->Release(dialog);
    if (should_uninit) CoUninitialize();
    return status;
}
