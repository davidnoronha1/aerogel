import type { TreeNodeChild } from "../services/diskscan";

export type ColorSchemeId =
  | "monochrome"
  | "category"
  | "ocean"
  | "sunset"
  | "neon"
  | "forest";

export interface ColorSchemeDef {
  id: ColorSchemeId;
  label: string;
  description: string;
  previewColors: string[];
}

export const COLOR_SCHEMES: ColorSchemeDef[] = [
  {
    id: "monochrome",
    label: "Monochrome",
    description: "Subtle dark slate and zinc monochrome shades",
    previewColors: ["#202024", "#2e2e33", "#3e3e46", "#4f4f5a"],
  },
  {
    id: "category",
    label: "File Types",
    description: "Color-coded by file category (Media, Code, Archives, Docs)",
    previewColors: ["#8b5cf6", "#06b6d4", "#10b981", "#f59e0b"],
  },
  {
    id: "ocean",
    label: "Ocean",
    description: "Deep oceanic blues, cyans, and teals",
    previewColors: ["#0369a1", "#0891b2", "#06b6d4", "#14b8a6"],
  },
  {
    id: "sunset",
    label: "Sunset",
    description: "Warm crimson, rose, amber, and coral tones",
    previewColors: ["#be123c", "#e11d48", "#ea580c", "#d97706"],
  },
  {
    id: "neon",
    label: "Cyberpunk",
    description: "High-contrast neon pink, violet, electric blue, and lime",
    previewColors: ["#ec4899", "#a855f7", "#3b82f6", "#10b981"],
  },
  {
    id: "forest",
    label: "Forest",
    description: "Natural pine, emerald, moss, and sage greens",
    previewColors: ["#166534", "#15803d", "#22c55e", "#65a30d"],
  },
];

const PALETTES: Record<Exclude<ColorSchemeId, "category">, string[]> = {
  monochrome: [
    "#18181b",
    "#202024",
    "#27272b",
    "#2e2e33",
    "#36363c",
    "#3e3e46",
    "#464650",
    "#4f4f5a",
  ],
  ocean: [
    "#082f49",
    "#0c4a6e",
    "#0369a1",
    "#0284c7",
    "#0ea5e9",
    "#0891b2",
    "#06b6d4",
    "#14b8a6",
  ],
  sunset: [
    "#4c0519",
    "#881337",
    "#9f1239",
    "#be123c",
    "#e11d48",
    "#c2410c",
    "#ea580c",
    "#d97706",
  ],
  neon: [
    "#831843",
    "#be185d",
    "#db2777",
    "#9333ea",
    "#6366f1",
    "#2563eb",
    "#06b6d4",
    "#059669",
  ],
  forest: [
    "#052e16",
    "#14532d",
    "#166534",
    "#15803d",
    "#16a34a",
    "#22c55e",
    "#4d7c0f",
    "#65a30d",
  ],
};

function getCategoryColor(name: string, isDir: boolean): string {
  if (isDir) return "#27272a";
  const ext = name.split(".").pop()?.toLowerCase() || "";
  switch (ext) {
    // Images
    case "png":
    case "jpg":
    case "jpeg":
    case "gif":
    case "webp":
    case "svg":
    case "ico":
    case "bmp":
    case "tiff":
    case "heic":
    case "raw":
    case "psd":
      return "#10b981"; // Emerald green

    // Video
    case "mp4":
    case "mkv":
    case "mov":
    case "avi":
    case "webm":
    case "flv":
    case "wmv":
    case "m4v":
    case "m2ts":
    case "mts":
      return "#8b5cf6"; // Purple

    // Audio
    case "mp3":
    case "wav":
    case "flac":
    case "aac":
    case "ogg":
    case "m4a":
    case "wma":
    case "opus":
      return "#ec4899"; // Pink

    // Archives & Compressed
    case "zip":
    case "tar":
    case "gz":
    case "bz2":
    case "7z":
    case "rar":
    case "xz":
    case "zst":
    case "tgz":
    case "cab":
      return "#f59e0b"; // Amber

    // Code & Markup
    case "js":
    case "ts":
    case "tsx":
    case "jsx":
    case "zig":
    case "c":
    case "cpp":
    case "h":
    case "hpp":
    case "rs":
    case "go":
    case "py":
    case "rb":
    case "php":
    case "java":
    case "kt":
    case "swift":
    case "json":
    case "html":
    case "css":
    case "scss":
    case "sh":
    case "bash":
    case "yml":
    case "yaml":
    case "toml":
    case "xml":
    case "sql":
      return "#06b6d4"; // Cyan

    // Executables / Binaries / Libs
    case "exe":
    case "so":
    case "dylib":
    case "dll":
    case "bin":
    case "app":
    case "o":
    case "a":
    case "elf":
      return "#ef4444"; // Red

    // Documents
    case "pdf":
    case "doc":
    case "docx":
    case "txt":
    case "md":
    case "rtf":
    case "csv":
    case "xlsx":
    case "xls":
    case "pptx":
    case "epub":
      return "#3b82f6"; // Blue

    // Disk Images & Virtual Machines
    case "iso":
    case "img":
    case "dmg":
    case "vmdk":
    case "qcow2":
    case "vdi":
      return "#eab308"; // Yellow

    default:
      return "#52525b"; // Neutral zinc
  }
}

export function getColorForChild(
  child: TreeNodeChild,
  scheme: ColorSchemeId = "monochrome",
): string {
  if (child.isAggregate) {
    return "#131316";
  }

  if (scheme === "category") {
    return getCategoryColor(child.name, child.isDir);
  }

  const palette = PALETTES[scheme] || PALETTES.monochrome;
  let h = 0;
  const name = child.name;
  for (let i = 0; i < name.length; i++) {
    h = (h * 31 + name.charCodeAt(i)) >>> 0;
  }
  return palette[h % palette.length];
}
