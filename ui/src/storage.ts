// File System Access helpers shared by the web apps.

interface PermissionCapableHandle {
  queryPermission(descriptor: { mode: "read" | "readwrite" }): Promise<PermissionState>;
  requestPermission(descriptor: { mode: "read" | "readwrite" }): Promise<PermissionState>;
}

/** Whether `handle` may be used in `mode`. With `ask` (needs a user gesture), asks if it may not. */
export async function ensurePermission(
  handle: FileSystemHandle,
  mode: "read" | "readwrite",
  ask = true,
): Promise<boolean> {
  const h = handle as unknown as PermissionCapableHandle;
  if ((await h.queryPermission({ mode })) === "granted") return true;
  return ask && (await h.requestPermission({ mode })) === "granted";
}

/**
 * Replaces the content of `handle`. createWritable() writes a swap file and renames it over the
 * original on close, so a failed write leaves the old file in place.
 */
export async function writeFile(handle: FileSystemFileHandle, data: FileSystemWriteChunkType): Promise<void> {
  const writable = await handle.createWritable();
  try {
    await writable.write(data);
    await writable.close();
  } catch (err) {
    await writable.abort().catch(() => {});
    throw err;
  }
}
