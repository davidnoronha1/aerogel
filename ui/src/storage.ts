// IndexedDB and File System Access helpers shared by the web apps.

/**
 * One object store of the database `name` (`options` as for createObjectStore). Returns
 * run(mode, fn), which makes the request fn(store) in its own transaction and resolves with the
 * request's result once the transaction is complete.
 */
export function idbStore(name: string, store: string, options?: IDBObjectStoreParameters) {
  const open = () =>
    new Promise<IDBDatabase>((resolve, reject) => {
      const req = indexedDB.open(name, 1);
      req.onupgradeneeded = () => req.result.createObjectStore(store, options);
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => reject(req.error);
    });
  return async <T = unknown>(mode: IDBTransactionMode, fn: (os: IDBObjectStore) => IDBRequest<T>): Promise<T> => {
    const db = await open();
    return new Promise<T>((resolve, reject) => {
      const tx = db.transaction(store, mode);
      const req = fn(tx.objectStore(store));
      tx.oncomplete = () => {
        db.close();
        resolve(req.result);
      };
      tx.onerror = () => {
        db.close();
        reject(tx.error);
      };
    });
  };
}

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
