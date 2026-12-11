<script lang="ts">
  import { onMount, tick } from "svelte";
  import { invoke } from "@tauri-apps/api/core";
  import type { ClipboardItem, Snippet } from "$lib/types";
  import { listen } from "@tauri-apps/api/event";
  import { save, open } from "@tauri-apps/plugin-dialog";
  import { platform } from "@tauri-apps/plugin-os";
  import { getVersion } from "@tauri-apps/api/app";
  import { buildSearchQuery, clipPreview } from "$lib/filters";
  import { getKeyLabels, getShortcutSections, getNamedShortcuts, prettyAccelerator } from "$lib/shortcuts";
  import { getAvailableUpdate, downloadUpdate, dismissUpdate, isUpdateDismissed, getLastSeenVersion, setLastSeenVersion, getOwnReleaseNotes } from "$lib/updater";
  import { goto } from "$app/navigation";
  import { showToast } from "$lib/toast";
  import Toaster from "$lib/Toaster.svelte";
  import { getStoredTheme, resolveTheme, setTheme } from "$lib/theme";
  import "../app.css";

  // ── Core state ─────────────────────────────────────────
  let history = $state<ClipboardItem[]>([]);
  let allItems = $state<ClipboardItem[]>([]); // unfiltered, for sidebar counts
  let groups = $state<string[]>([]);
  let searchQuery = $state("");
  let selectedIndex = $state(0);
  let container = $state<HTMLDivElement | null>(null);
  let searchInput = $state<HTMLInputElement | null>(null);
  let isCategorizing = $state(false);
  let categorizingItemId = $state<number | null>(null);
  let isViewingGroups = $state(false);
  let capturePaused = $state(false);
  let selectedGroup = $state<string | null>(null);
  // Which primary section the main content area shows.
  let activeView = $state<"clips" | "pasteStack" | "snippets">("clips");
  // Content-type filter for the Clips view's pill row (independent of selectedGroup).
  let typeFilter = $state<"all" | "text" | "link" | "image" | "files" | "code">("all");
  let listViewMode = $state<"list" | "grid">(
    (typeof localStorage !== "undefined" && localStorage.getItem("clipora-view-mode") === "grid") ? "grid" : "list",
  );
  function setListViewMode(mode: "list" | "grid") {
    listViewMode = mode;
    try { localStorage.setItem("clipora-view-mode", mode); } catch { /* storage unavailable */ }
  }
  let newGroupName = $state("");
  let editingGroup = $state<string | null>(null);
  let editGroupName = $state("");
  let expandedItems = $state<number[]>([]);
  let appVersion = $state("1.0.0");
  let flashingItemId = $state<number | null>(null);
  let flashTimer: number | null = null;

  // ── Modal / IO state ───────────────────────────────────
  let showExportModal = $state(false);
  let showImportModal = $state(false);
  let exportSelectedGroups = $state<string[]>([]);
  let importMode = $state<"merge" | "replace">("merge");
  let processingIO = $state(false);
  let showHelpModal = $state(false);
  let showAboutModal = $state(false);
  let showWhatsNewModal = $state(false);
  let whatsNewVersion = $state("");
  let whatsNewNotes = $state<string | null>(null);

  // Transforms shared by "Copy as" (F3) and per-app paste rules (F5).
  const TRANSFORM_OPTIONS: { value: string; label: string }[] = [
    { value: "trim", label: "Plain text (trim)" },
    { value: "uppercase", label: "UPPERCASE" },
    { value: "lowercase", label: "lowercase" },
    { value: "slugify", label: "Slugify" },
    { value: "json_pretty", label: "Pretty JSON" },
    { value: "json_minify", label: "Minify JSON" },
    { value: "base64_encode", label: "Base64 encode" },
    { value: "base64_decode", label: "Base64 decode" },
    { value: "url_encode", label: "URL encode" },
    { value: "url_decode", label: "URL decode" },
  ];

  // ── F3: Copy as / paste as ──────────────────────────────
  let copyAsTarget = $state<ClipboardItem | null>(null);
  async function copyAsItem(item: ClipboardItem, transform: string, label: string) {
    try {
      await invoke("copy_as", { id: item.id, transform });
      copyAsTarget = null;
      showToast(`Copied as ${label}`, "success");
    } catch (e) { showToast("Failed: " + e, "error"); }
  }

  // ── Global shortcuts (read-only here; edited on the Settings page) ───────
  // Loaded for display so the Help section & hints reflect the user's bindings.
  let customShortcuts = $state<Record<string, string>>({});
  async function loadShortcuts() {
    try { customShortcuts = (await invoke("get_shortcuts")) as Record<string, string>; }
    catch (e) { console.error("Failed to load shortcuts:", e); }
  }

  // ── Snippets (with smart variables) ─────────────────────
  let snippets = $state<Snippet[]>([]);
  let editSnippetId = $state<number | null>(null); // null = list view, -1 = new, >0 = editing
  let editSnippetName = $state("");
  let editSnippetBody = $state("");
  let useSnippetTarget = $state<Snippet | null>(null);
  let snippetInputs = $state<{ label: string; value: string }[]>([]);

  async function loadSnippets() {
    try { snippets = (await invoke("list_snippets")) as Snippet[]; }
    catch { snippets = []; }
  }
  function startNewSnippet() { editSnippetId = -1; editSnippetName = ""; editSnippetBody = ""; }
  function startEditSnippet(s: Snippet) { editSnippetId = s.id; editSnippetName = s.name; editSnippetBody = s.body; }
  function cancelSnippetEdit() { editSnippetId = null; }
  async function saveSnippet() {
    if (!editSnippetName.trim() || !editSnippetBody.trim()) { showToast("Name and body required", "error"); return; }
    try {
      await invoke("save_snippet", { name: editSnippetName.trim(), body: editSnippetBody });
      editSnippetId = null;
      await loadSnippets();
      showToast("Snippet saved", "success");
    } catch (e) { showToast("Failed: " + e, "error"); }
  }
  async function removeSnippet(id: number) {
    try { await invoke("delete_snippet", { id }); await loadSnippets(); }
    catch (e) { showToast("Failed: " + e, "error"); }
  }
  function parseSnippetInputs(body: string): string[] {
    const re = /\{\{input:([^}]+)\}\}/g;
    const set = new Set<string>();
    let m: RegExpExecArray | null;
    while ((m = re.exec(body))) set.add(m[1].trim());
    return [...set];
  }
  async function useSnippet(s: Snippet) {
    const labels = parseSnippetInputs(s.body);
    if (labels.length > 0) {
      useSnippetTarget = s;
      snippetInputs = labels.map(label => ({ label, value: "" }));
    } else {
      await renderAndCopySnippet(s.body, {});
    }
  }
  async function renderAndCopySnippet(body: string, inputs: Record<string, string>) {
    try {
      const clip = allItems[0] && !allItems[0].is_sensitive ? allItems[0].raw_content : "";
      const out = (await invoke("render_snippet", { body, clipboard: clip, inputs })) as string;
      await invoke("set_clipboard_text", { text: out });
      useSnippetTarget = null;
      showToast("Snippet copied to clipboard", "success");
    } catch (e) { showToast("Failed: " + e, "error"); }
  }
  async function confirmSnippetInputs() {
    if (!useSnippetTarget) return;
    const inputs: Record<string, string> = {};
    for (const f of snippetInputs) inputs[f.label] = f.value;
    await renderAndCopySnippet(useSnippetTarget.body, inputs);
  }

  let currentPlatform = $state<string>("macos");
  let macAccessibilityGranted = $state(true);
  let checkingMacAccessibility = $state(false);
  let showMoreMenu = $state(false);
  let pasteStack = $state<ClipboardItem[]>([]);
  let updateAvailable = $state(false);
  let latestVersion = $state("");
  let showAddItemModal = $state(false);
  let newItemContent = $state("");
  let newItemDescription = $state("");
  let newItemGroupInput = $state("");
  let importGroupNameInput = $state("");
  let showImportGroupModal = $state(false);
  let importGroupPath = $state("");

  // ── Edit item modal state ──────────────────────────────
  let showEditModal = $state(false);
  let editingItem = $state<ClipboardItem | null>(null);
  let editContent = $state("");
  let editDescription = $state("");


  let confirmModal = $state<{ message: string; onConfirm: () => void } | null>(null);
  function confirmAction(message: string, onConfirm: () => void) {
    confirmModal = { message, onConfirm };
  }

  // Content-type bucket for the pill row filter — shares its logic with
  // typeInfo()'s per-row label below, just without a pre-parsed urlInfo/codeLang.
  function classify(item: ClipboardItem): "text" | "link" | "image" | "files" | "code" {
    if (item.content_type === "image") return "image";
    if (item.content_type === "files") return "files";
    if (!item.is_sensitive) {
      if (parseUrl(item.raw_content)) return "link";
      if (detectCodeLang(item.raw_content)) return "code";
    }
    return "text";
  }

  let typeCounts = $derived.by(() => {
    const counts = { all: history.length, text: 0, link: 0, image: 0, files: 0, code: 0 };
    for (const i of history) counts[classify(i)]++;
    return counts;
  });

  // ── Derived: type-filtered, pinned-first sort ──────────
  let displayHistory = $derived.by(() => {
    const base = typeFilter === "all" ? history : history.filter(i => classify(i) === typeFilter);
    return [...base.filter(i => i.is_permanent), ...base.filter(i => !i.is_permanent)];
  });

  // ── Derived: time-grouped display history ──────────────
  interface IndexedItem { item: ClipboardItem; index: number }
  interface GroupedHistory {
    pinned: IndexedItem[];
    today: IndexedItem[];
    yesterday: IndexedItem[];
    thisWeek: IndexedItem[];
    older: IndexedItem[];
  }

  // SQLite stores created_at as UTC ("YYYY-MM-DD HH:MM:SS", no timezone). JS
  // would parse that space-separated string as *local* time, shifting it by the
  // timezone offset — so treat it explicitly as UTC.
  function toLocalDate(s: string): Date {
    if (s && s.includes(" ") && !s.includes("T")) {
      return new Date(s.replace(" ", "T") + "Z");
    }
    return new Date(s);
  }

  let groupedHistory = $derived.by((): GroupedHistory => {
    const now = new Date();
    const todayStart    = new Date(now.getFullYear(), now.getMonth(), now.getDate());
    const yesterStart   = new Date(todayStart.getTime() - 86_400_000);
    const weekStart     = new Date(todayStart.getTime() - 7 * 86_400_000);
    const result: GroupedHistory = { pinned: [], today: [], yesterday: [], thisWeek: [], older: [] };
    displayHistory.forEach((item, index) => {
      if (item.is_permanent) { result.pinned.push({ item, index }); return; }
      const d = toLocalDate(item.created_at);
      if      (d >= todayStart)  result.today.push({ item, index });
      else if (d >= yesterStart) result.yesterday.push({ item, index });
      else if (d >= weekStart)   result.thisWeek.push({ item, index });
      else                       result.older.push({ item, index });
    });
    return result;
  });

  // ── Derived: sidebar counts ────────────────────────────
  let sidebarCounts = $derived.by(() => {
    const groupCounts: Record<string, number> = {};
    for (const g of groups) {
      groupCounts[g] = allItems.filter(i => i.groups?.includes(g)).length;
    }
    return { all: allItems.length, groups: groupCounts };
  });

  // ── Platform / version ─────────────────────────────────
  // OS-native key labels & full shortcut list — single source of truth in $lib/shortcuts.
  let keyLabels = $derived(getKeyLabels(currentPlatform));
  let shortcutSections = $derived(getShortcutSections(currentPlatform));
  let namedShortcuts = $derived(getNamedShortcuts(currentPlatform));
  let modKey  = $derived(keyLabels.mod);

  // Live, OS-native labels for the rebindable GLOBAL shortcuts (fall back to
  // the static defaults until the saved config has loaded).
  let globalLabels = $derived({
    open_popup: customShortcuts.open_popup ? prettyAccelerator(customShortcuts.open_popup, currentPlatform) : namedShortcuts.openPopup,
    copy_stack: customShortcuts.copy_stack ? prettyAccelerator(customShortcuts.copy_stack, currentPlatform) : namedShortcuts.copyToStack,
    paste_stack: customShortcuts.paste_stack ? prettyAccelerator(customShortcuts.paste_stack, currentPlatform) : namedShortcuts.pasteStack,
  });

  // Help list with the Global section overridden by the live bindings.
  let helpSections = $derived.by(() => {
    const overrides: Record<string, string> = {
      "Open quick popup (anywhere)": globalLabels.open_popup,
      "Copy selection to stack (any app)": globalLabels.copy_stack,
      "Paste next item from stack": globalLabels.paste_stack,
    };
    return shortcutSections.map((sec) => ({
      ...sec,
      items: sec.items.map((it) => (overrides[it.label] ? { ...it, keys: overrides[it.label] } : it)),
    }));
  });

  onMount(async () => {
    isDarkTheme = resolveTheme(getStoredTheme()) === "dark";
    try {
      currentPlatform = await platform();
      appVersion = await getVersion();
      checkWhatsNew(appVersion);
      await loadShortcuts();
      await refreshMacAccessibilityStatus();
      try { capturePaused = (await invoke("get_capture_paused")) as boolean; } catch { /* keep default */ }
      setTimeout(checkForUpdates, 2000);
    } catch (e) { console.error(e); }
  });

  // Toggle clipboard capture; backend persists the choice and broadcasts the
  // change so any other window's pill stays in sync.
  async function toggleCapture() {
    const next = !capturePaused;
    capturePaused = next; // optimistic
    try { await invoke("set_capture_paused", { paused: next }); }
    catch (e) { capturePaused = !next; console.error(e); }
  }

  // ── Helpers ────────────────────────────────────────────

  function relativeTime(dateStr: string): string {
    const date = toLocalDate(dateStr);
    const diff = Date.now() - date.getTime();
    const m = Math.floor(diff / 60_000);
    const h = Math.floor(diff / 3_600_000);
    const d = Math.floor(diff / 86_400_000);
    if (m < 1)  return "just now";
    if (m < 60) return `${m}m ago`;
    if (h < 24) return `${h}h ago`;
    if (d === 1) return "Yesterday";
    if (d < 7)  return date.toLocaleDateString([], { weekday: "short" });
    return date.toLocaleDateString([], { month: "short", day: "numeric" });
  }

  function parseUrl(content: string): { domain: string; path: string } | null {
    try {
      if (!content.trim().startsWith("http")) return null;
      const u = new URL(content.trim());
      const domain = u.hostname.replace(/^www\./, "");
      const path = u.pathname + u.search + u.hash;
      return { domain, path: path === "/" ? "" : path };
    } catch { return null; }
  }

  function detectCodeLang(content: string): string | null {
    const c = content.trim();
    if (/^(const|let|var|function\s|class\s|import\s|export\s|async\s|=>\s*{)/.test(c)) return "JS/TS";
    if (/^(def |class |import |from \w+ import|print\(|if __name__)/.test(c)) return "Python";
    if (/^(<[a-zA-Z]|<!DOCTYPE|<!--)/.test(c)) return "HTML";
    if (/^(SELECT|INSERT|UPDATE|DELETE|CREATE|DROP|ALTER)\s/i.test(c)) return "SQL";
    if (/^(git |npm |yarn |pip |brew |docker |kubectl |curl |wget |chmod |sudo )/.test(c)) return "Shell";
    if (/^\s*[{\[]/.test(c) && c.length > 10) {
      try { JSON.parse(c); return "JSON"; } catch { /* not json */ }
    }
    return null;
  }

  // Content-type label + pill class shown at the end of each clip row.
  function typeInfo(item: ClipboardItem, urlInfo: unknown, codeLang: string | null): { label: string; cls: string } {
    if (item.content_type === "image") return { label: "Image", cls: "pill-image" };
    if (item.content_type === "files") return { label: "Files", cls: "pill-image" };
    if (item.is_sensitive) return { label: "Secure", cls: "pill-secure" };
    if (urlInfo) return { label: "Link", cls: "pill-link" };
    if (codeLang) return { label: "Code", cls: "pill-code" };
    return { label: "Text", cls: "pill-text" };
  }

  let isDarkTheme = $state(true);
  function toggleQuickTheme() {
    const next = resolveTheme(getStoredTheme()) === "dark" ? "light" : "dark";
    setTheme(next);
    isDarkTheme = next === "dark";
  }

  // Deterministic color per group name, purely for the small sidebar dot.
  const GROUP_DOT_COLORS = ["#3B82F6", "#DB2777", "#15803D", "#D97706", "#7C3AED"];
  function groupDotColor(name: string): string {
    let h = 0;
    for (let i = 0; i < name.length; i++) h = (h * 31 + name.charCodeAt(i)) | 0;
    return GROUP_DOT_COLORS[Math.abs(h) % GROUP_DOT_COLORS.length];
  }

  // ── Data loading ───────────────────────────────────────

  // ── Image thumbnails / file helpers ─────────────────────
  let thumbCache = $state<Record<number, string>>({}); // image id → data URL
  let fileThumbCache = $state<Record<string, string>>({}); // file path → data URL (image files)
  const IMAGE_EXT = /\.(png|jpe?g|gif|webp|bmp)$/i;
  function isImagePath(p: string): boolean { return IMAGE_EXT.test(p); }

  async function loadThumbnails(items: ClipboardItem[]) {
    // Fetch all missing thumbnails concurrently and commit each cache once,
    // instead of awaiting serially and re-rendering per item.
    const imgJobs: Promise<[number, string] | null>[] = [];
    const fileJobs: Promise<[string, string]>[] = [];

    for (const item of items) {
      if (item.content_type === "image" && !thumbCache[item.id]) {
        imgJobs.push(
          (invoke("get_image_thumbnail", { id: item.id }) as Promise<string>)
            .then((url): [number, string] => [item.id, url])
            .catch(() => null),
        );
      } else if (item.content_type === "files") {
        for (const f of parseFiles(item.raw_content)) {
          if (isImagePath(f) && !(f in fileThumbCache)) {
            fileJobs.push(
              (invoke("get_file_thumbnail", { path: f }) as Promise<string>)
                .then((url): [string, string] => [f, url])
                .catch((): [string, string] => [f, ""]), // mark attempted
            );
          }
        }
      }
    }

    if (imgJobs.length) {
      const add: Record<number, string> = {};
      for (const r of await Promise.all(imgJobs)) if (r) add[r[0]] = r[1];
      if (Object.keys(add).length) thumbCache = { ...thumbCache, ...add };
    }
    if (fileJobs.length) {
      const add: Record<string, string> = {};
      for (const [f, url] of await Promise.all(fileJobs)) add[f] = url;
      fileThumbCache = { ...fileThumbCache, ...add };
    }
  }

  // ── Sensitive items (encrypt + mask) ───────────────────
  let revealedCache = $state<Record<number, string>>({}); // id → decrypted plaintext (while revealed)

  async function toggleSensitive(item: ClipboardItem) {
    try {
      await invoke("set_item_sensitive", { id: item.id, sensitive: !item.is_sensitive });
      hideRevealed(item.id);
      await refreshAll();
      showToast(item.is_sensitive ? "Unmasked" : "Masked & encrypted", "success");
    } catch (e) { showToast("Failed: " + e, "error"); }
  }

  async function revealItem(item: ClipboardItem) {
    try {
      const text = (await invoke("reveal_item", { id: item.id })) as string;
      revealedCache = { ...revealedCache, [item.id]: text };
    } catch (e) { showToast("Couldn't reveal: " + e, "error"); }
  }

  function hideRevealed(id: number) {
    const c = { ...revealedCache };
    delete c[id];
    revealedCache = c;
  }

  // ── Paste stack (multi-paste queue) ─────────────────────
  async function loadStack() {
    try { pasteStack = (await invoke("stack_list")) as ClipboardItem[]; }
    catch { /* ignore */ }
  }
  async function addToStack(item: ClipboardItem) {
    try { await invoke("stack_add", { id: item.id }); showToast("Added to paste stack", "success"); }
    catch (e) { showToast("Failed: " + e, "error"); }
  }
  async function removeFromStack(id: number) {
    try { await invoke("stack_remove", { id }); } catch { /* ignore */ }
  }
  async function clearStack() {
    try { await invoke("stack_clear"); } catch { /* ignore */ }
  }
  function stackItemLabel(item: ClipboardItem): string {
    if (item.is_sensitive) return "•••••• (masked)";
    if (item.content_type === "image") return "[Image]";
    if (item.content_type === "files") {
      const f = parseFiles(item.raw_content);
      return f.length ? baseName(f[0]) + (f.length > 1 ? ` +${f.length - 1}` : "") : "[Files]";
    }
    return item.raw_content;
  }

  function parseFiles(raw: string): string[] {
    try { const a = JSON.parse(raw); return Array.isArray(a) ? a : []; }
    catch { return []; }
  }
  function baseName(p: string): string { return p.replace(/\/+$/, "").split("/").pop() || p; }
  function fileExt(p: string): string {
    const name = baseName(p);
    const i = name.lastIndexOf(".");
    if (i <= 0 || i === name.length - 1) return "FILE";
    return name.slice(i + 1).toUpperCase().slice(0, 4);
  }

  async function loadHistory() {
    try {
      const search = selectedGroup
        ? buildSearchQuery(selectedGroup, searchQuery)
        : buildSearchQuery(null, searchQuery);
      const data = (await invoke("get_history", { search: search || null })) as ClipboardItem[];
      history = data;
      if (selectedIndex >= history.length) selectedIndex = Math.max(0, history.length - 1);
      loadThumbnails(data);
    } catch (e) { console.error("Failed to load history:", e); }
  }

  async function loadAllItems() {
    try {
      const data = (await invoke("get_history", { search: null })) as ClipboardItem[];
      allItems = data;
    } catch { /* non-critical */ }
  }

  async function loadGroups() {
    try { groups = (await invoke("get_categories")) as string[]; }
    catch (e) { console.error("Failed to load groups:", e); }
  }

  async function refreshAll() {
    await Promise.all([loadHistory(), loadGroups(), loadAllItems()]);
  }

  async function openImportModal() {
    importMode = "merge";
    showImportModal = true;
  }

  // ── Update notice ──────────────────────────────────────
  //
  // Detection only. In-app download/install was removed: it failed on every
  // shipped build, so the banner now points at the platform installer, which
  // is the one path that actually works. See $lib/updater.

  async function checkForUpdates() {
    const update = await getAvailableUpdate();
    if (!update || isUpdateDismissed(update.version)) return;
    latestVersion = update.version;
    updateAvailable = true;
  }

  // Opens the .dmg / -setup.exe / .AppImage for this machine in the browser.
  async function openUpdateDownload() {
    try {
      await downloadUpdate();
    } catch (e) {
      console.error("Opening the update download failed:", e);
      showToast("Couldn't open the download page", "error");
    }
  }

  function dismissUpdateNotice() {
    dismissUpdate(latestVersion);
    updateAvailable = false;
  }

  // One-time "what's new" popup, shown only when this version differs from
  // the last one this install recorded (so a fresh install stays silent —
  // there's nothing "new" to compare against yet).
  async function checkWhatsNew(version: string) {
    const lastSeen = getLastSeenVersion();
    if (lastSeen && lastSeen !== version) {
      whatsNewVersion = version;
      showWhatsNewModal = true;
      whatsNewNotes = await getOwnReleaseNotes(version);
    }
    setLastSeenVersion(version);
  }

  // ── Group management ───────────────────────────────────

  async function createGroup() {
    if (!newGroupName.trim()) return;
    try { await invoke("create_group", { name: newGroupName.trim() }); newGroupName = ""; await loadGroups(); }
    catch (e) { console.error(e); }
  }

  async function deleteGroup(name: string) {
    confirmAction(`Delete group "${name}"? Items will NOT be deleted.`, async () => {
      try {
        await invoke("delete_group", { name });
        if (selectedGroup === name) selectedGroup = null;
        await refreshAll();
        showToast(`Group "${name}" deleted`, "success");
      } catch (e) { showToast("Failed: " + e, "error"); }
    });
  }

  async function renameGroup() {
    if (!editingGroup || !editGroupName.trim()) return;
    try {
      await invoke("rename_group", { oldName: editingGroup, newName: editGroupName.trim() });
      if (selectedGroup === editingGroup) selectedGroup = editGroupName.trim();
      editingGroup = null; editGroupName = "";
      await refreshAll();
    } catch (e) { console.error(e); }
  }

  // ── Backup / restore ───────────────────────────────────

  async function openExportModal() {
    exportSelectedGroups = [];
    if (selectedGroup && !["URL","Dev","Code","Images","Text","Files"].includes(selectedGroup))
      exportSelectedGroups = [selectedGroup];
    showExportModal = true;
  }

  async function performExport() {
    try {
      const path = await save({ filters: [{ name: "JSON", extensions: ["json"] }], defaultPath: `clipora_backup_${new Date().toISOString().split("T")[0]}.json` });
      if (!path) return;
      processingIO = true;
      await invoke("backup_data", { path, groups: exportSelectedGroups.length > 0 ? exportSelectedGroups : [] });
      showExportModal = false; showToast("Export successful", "success");
    } catch (e) { showToast("Export failed: " + e, "error"); }
    finally { processingIO = false; }
  }

  async function performImport() {
    try {
      const path = await open({ filters: [{ name: "JSON", extensions: ["json"] }] });
      if (path) {
        processingIO = true;
        await invoke("restore_data", { path: path as string, mode: importMode });
        showImportModal = false;
        await refreshAll();
        showToast("Import successful", "success");
      }
    } catch (e) { showToast("Import failed: " + e, "error"); }
    finally { processingIO = false; }
  }

  async function exportGroup(name: string) {
    try {
      const path = await save({ filters: [{ name: "Text", extensions: ["txt"] }], defaultPath: `${name}_export.txt` });
      if (path && typeof path === "string") { await invoke("export_group", { name, path }); showToast("Exported", "success"); }
    } catch (e) { showToast("Export failed: " + e, "error"); }
  }

  async function exportAllTxt() {
    try {
      const path = await save({ filters: [{ name: "Text", extensions: ["txt"] }], defaultPath: "clipora_full_export.txt" });
      if (path && typeof path === "string") { await invoke("export_all_txt", { path }); showToast("Export successful", "success"); }
    } catch (e) { showToast("Export failed: " + e, "error"); }
  }

  async function importGroup() {
    try {
      const path = await open({ filters: [{ name: "Text", extensions: ["txt"] }] });
      if (path && typeof path === "string") { importGroupPath = path; importGroupNameInput = ""; showImportGroupModal = true; }
    } catch (e) { showToast("Failed to open: " + e, "error"); }
  }

  async function confirmImportGroup() {
    if (!importGroupNameInput.trim()) return;
    try {
      await invoke("import_group", { name: importGroupNameInput.trim(), path: importGroupPath });
      await refreshAll(); showImportGroupModal = false; showToast("Group imported", "success");
    } catch (e) { showToast("Import failed: " + e, "error"); }
  }

  // ── Item actions ───────────────────────────────────────

  async function togglePermanent(item: ClipboardItem) {
    await invoke("toggle_permanent", { id: item.id }); await refreshAll();
  }

  async function deleteItem(item: ClipboardItem) {
    if (!item) return;
    await invoke("delete_entry", { id: item.id }); await loadHistory(); await loadAllItems();
  }

  async function moveItemToGroup() {
    const itemId = categorizingItemId || (displayHistory[selectedIndex] ? displayHistory[selectedIndex].id : null);
    if (!itemId || !newGroupName.trim()) return;
    try {
      await invoke("add_to_group", { itemId, groupName: newGroupName.trim() });
      isCategorizing = false; newGroupName = "";
      await refreshAll();
    } catch (e) { console.error(e); }
  }

  async function removeFromGroup(item: ClipboardItem, group: string) {
    try { await invoke("remove_from_group", { itemId: item.id, groupName: group }); await loadHistory(); await loadAllItems(); }
    catch (e) { console.error(e); }
  }

  // ── Copy — primary action ──────────────────────────────
  async function copyItem(item: ClipboardItem, index: number) {
    selectedIndex = index;
    try {
      await invoke("copy_item_to_clipboard", { id: item.id });
      // Flash the card
      if (flashTimer) clearTimeout(flashTimer);
      flashingItemId = item.id;
      flashTimer = window.setTimeout(() => { flashingItemId = null; flashTimer = null; }, 380);
      // Unified toast confirmation
      showToast("Copied to clipboard", "success");
    } catch (err) { console.error("Failed to copy:", err); }
  }

  async function addManualItem() {
    if (!newItemContent.trim()) return;
    try {
      await invoke("add_manual_item", {
        content: newItemContent.trim(),
        description: newItemDescription.trim() || null,
        groupName: newItemGroupInput.trim() || null,
      });
      newItemContent = ""; newItemDescription = ""; newItemGroupInput = selectedGroup || "";
      showAddItemModal = false;
      await refreshAll();
      showToast("Item added", "success");
    } catch (e) { showToast("Failed to add: " + e, "error"); }
  }

  function openEditModal(item: ClipboardItem) {
    if (item.is_sensitive) {
      showToast("Unmask this item before editing", "info");
      return;
    }
    editingItem = item;
    editContent = item.raw_content;
    editDescription = item.description || "";
    showEditModal = true;
  }

  async function saveEditItem() {
    if (!editingItem || !editContent.trim()) return;
    try {
      await invoke("update_item", {
        id: editingItem.id,
        content: editContent.trim(),
        description: editDescription.trim() || null,
      });
      showEditModal = false;
      editingItem = null;
      await refreshAll();
      showToast("Item updated", "success");
    } catch (e) { showToast("Failed to update: " + e, "error"); }
  }

  // ── Keyboard ───────────────────────────────────────────
  function handleKeydown(e: KeyboardEvent) {
    // Mod(Cmd/Ctrl)+1–9: instant copy
    const num = parseInt(e.key);
    if (!isNaN(num) && num >= 1 && num <= 9 && (e.metaKey || e.ctrlKey)) {
      e.preventDefault();
      const item = displayHistory[num - 1];
      if (item) copyItem(item, num - 1);
      return;
    }

    if (isCategorizing) {
      if (e.key === "Enter") { e.preventDefault(); moveItemToGroup(); }
      else if (e.key === "Escape") { isCategorizing = false; newGroupName = ""; }
      return;
    }

    if (showEditModal) {
      if (e.key === "Escape") showEditModal = false;
      return;
    }

    if (e.key === "Escape") invoke("close_window");
    else if (e.key === "ArrowDown") {
      e.preventDefault();
      selectedIndex = (selectedIndex + 1) % (displayHistory.length || 1);
      scrollIntoView();
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      selectedIndex = (selectedIndex - 1 + (displayHistory.length || 1)) % (displayHistory.length || 1);
      scrollIntoView();
    } else if (e.key === "Enter") {
      const item = displayHistory[selectedIndex];
      if (item) copyItem(item, selectedIndex);
    } else if (e.key === "Delete" || (e.metaKey && e.key === "Backspace")) {
      const item = displayHistory[selectedIndex];
      if (item) deleteItem(item);
    } else if (e.key === "p" && (e.metaKey || e.ctrlKey)) {
      const item = displayHistory[selectedIndex];
      if (item) togglePermanent(item);
    } else if (e.key === "c" && (e.metaKey || e.ctrlKey)) {
      const item = displayHistory[selectedIndex];
      if (item) { e.preventDefault(); categorizingItemId = item.id; isCategorizing = true; }
    } else if (e.key === "s" && (e.metaKey || e.ctrlKey)) {
      e.preventDefault();
      const item = displayHistory[selectedIndex];
      if (item) addToStack(item);
    } else if (e.key === "g" && (e.metaKey || e.ctrlKey)) {
      e.preventDefault();
      isViewingGroups = !isViewingGroups;
      if (isViewingGroups) loadGroups();
    }
  }

  function scrollIntoView() {
    if (!container) return;
    container.querySelector(`[data-index="${selectedIndex}"]`)?.scrollIntoView({ block: "nearest", behavior: "smooth" });
  }

  // ── Effects ────────────────────────────────────────────
  $effect(() => { if (selectedIndex !== undefined) scrollIntoView(); });

  // Debounced search/group reload: typing no longer fires a SQLite query +
  // fuzzy rerank on every keystroke. The deps below are tracked reactively.
  $effect(() => {
    // eslint-disable-next-line @typescript-eslint/no-unused-expressions
    searchQuery; selectedGroup; // track
    const t = setTimeout(loadHistory, 90);
    return () => clearTimeout(t);
  });

  // The type-filter pill row is client-side only (no reload needed), but a
  // stale selectedIndex could otherwise point past the shorter filtered list.
  $effect(() => { typeFilter; selectedIndex = 0; });

  // Coalesces bursts of clipboard captures into a single reload.
  let reloadTimer: ReturnType<typeof setTimeout> | null = null;
  function scheduleReload() {
    if (reloadTimer) clearTimeout(reloadTimer);
    reloadTimer = setTimeout(() => { reloadTimer = null; loadHistory(); loadAllItems(); }, 120);
  }

  onMount(() => {
    refreshAll();
    loadStack();
    window.addEventListener("keydown", handleKeydown);
    const noCtxMenu = (e: MouseEvent) => e.preventDefault();
    window.addEventListener("contextmenu", noCtxMenu);

    let unlistenFocus: () => void;
    let unlistenClipboard: () => void;
    let unlistenStack: () => void;
    let unlistenPaused: () => void;

    const setup = async () => {
      try {
        const uF = await listen("tauri://focus", async () => {
          await refreshAll(); await loadStack(); await tick(); searchInput?.focus();
        });
        unlistenFocus = uF;
        const uC = await listen("clipboard-updated", () => scheduleReload());
        unlistenClipboard = uC;
        const uS = await listen("stack-updated", async () => { await loadStack(); });
        unlistenStack = uS;
        const uP = await listen<boolean>("capture-paused-changed", (e) => { capturePaused = e.payload; });
        unlistenPaused = uP;
      } catch (e) { console.error(e); }
    };
    setup();

    return () => {
      window.removeEventListener("keydown", handleKeydown);
      window.removeEventListener("contextmenu", noCtxMenu);
      if (unlistenFocus) unlistenFocus();
      if (unlistenClipboard) unlistenClipboard();
      if (unlistenStack) unlistenStack();
      if (unlistenPaused) unlistenPaused();
    };
  });

  async function refreshMacAccessibilityStatus() {
    if (currentPlatform !== "macos") { macAccessibilityGranted = true; return; }
    try {
      checkingMacAccessibility = true;
      macAccessibilityGranted = (await invoke("get_macos_accessibility_status")) as boolean;
    } catch { macAccessibilityGranted = false; }
    finally { checkingMacAccessibility = false; }
  }

  async function openMacAccessibilitySettings() {
    try { await invoke("open_macos_accessibility_settings"); } catch { /* ignore */ }
  }


</script>

<!-- ═══════════════════════════════════════════════════════
     ROOT
════════════════════════════════════════════════════════ -->
<div class="flex flex-col h-screen bg-app text-fg overflow-hidden selection:bg-[#FF8A3D]/20">

  <!-- ── Header ─────────────────────────────────────── -->
  <header class="{currentPlatform === 'macos' ? 'mt-6' : ''} h-[44px] shrink-0 px-4 flex items-center justify-between bg-app border-b border-overlay/[0.09]">
    <!-- Capture status pill: click to pause/resume clipboard monitoring -->
    <button
      onclick={toggleCapture}
      aria-label={capturePaused ? "Resume clipboard capture" : "Pause clipboard capture"}
      title={capturePaused ? "Capture paused — click to resume" : "Capturing clipboard — click to pause"}
      class="group/cap flex items-center gap-2 h-[26px] pl-2 pr-2.5 rounded-full border transition-all
        {capturePaused
          ? 'border-overlay/[0.1] bg-overlay/[0.04] hover:bg-overlay/[0.07]'
          : 'border-[#AEB291]/[0.22] bg-[#AEB291]/[0.08] hover:bg-[#AEB291]/[0.12]'}"
    >
      <span class="relative flex h-[7px] w-[7px] shrink-0">
        {#if !capturePaused}
          <span class="absolute inline-flex h-full w-full rounded-full bg-[#AEB291] opacity-60 animate-ping"></span>
        {/if}
        <span class="relative inline-flex h-[7px] w-[7px] rounded-full {capturePaused ? 'bg-fg/30' : 'bg-[#AEB291]'}"></span>
      </span>
      <span class="text-[11px] font-semibold tracking-tight {capturePaused ? 'text-fg/45' : 'text-[#AEB291]'}">
        {capturePaused ? "Paused" : "Capturing"}
      </span>
      {#if sidebarCounts.all > 0}
        <span class="text-[11px] tabular-nums text-fg/30 group-hover/cap:text-fg/45 transition-colors">· {sidebarCounts.all}</span>
      {/if}
    </button>
    <div class="flex items-center gap-1">
      <!-- Paste stack: jumps to the Paste stack view in the sidebar -->
      <button
        onclick={() => { activeView = "pasteStack"; loadStack(); }}
        aria-label="Paste stack"
        title="Paste stack ({globalLabels.paste_stack} to paste next)"
        class="relative mr-1 h-[26px] w-[26px] flex items-center justify-center rounded-md transition-all {pasteStack.length > 0 ? 'text-[#FF8A3D] hover:bg-[#FF8A3D]/[0.12]' : 'text-fg/55 hover:text-fg/90 hover:bg-overlay/[0.09]'}"
      >
        <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 17 12 22 22 17"/><polyline points="2 12 12 17 22 12"/></svg>
        {#if pasteStack.length > 0}
          <span class="absolute -top-1 -right-1 min-w-[14px] h-[14px] px-[3px] rounded-full bg-[#FF8A3D] text-black text-[9px] font-bold flex items-center justify-center leading-none">{pasteStack.length}</span>
        {/if}
      </button>
      <button
        onclick={() => { newItemGroupInput = selectedGroup || ""; showAddItemModal = true; }}
        class="flex items-center gap-1.5 h-[26px] px-2.5 rounded-md text-[11px] font-semibold text-black transition-all bg-[#FF8A3D] hover:bg-[#ff9a56] active:scale-95 shadow-sm shadow-[#FF8A3D]/25"
      >
        <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>
        Add
      </button>
      <button
        onclick={toggleQuickTheme}
        aria-label={isDarkTheme ? "Switch to light theme" : "Switch to dark theme"}
        title={isDarkTheme ? "Switch to light theme" : "Switch to dark theme"}
        class="h-[26px] w-[26px] flex items-center justify-center rounded-md text-fg/55 hover:text-fg/90 hover:bg-overlay/[0.09] transition-all"
      >
        {#if isDarkTheme}
          <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/></svg>
        {:else}
          <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg>
        {/if}
      </button>
      <button
        onclick={() => goto("/settings")}
        aria-label="Settings"
        title="Settings"
        class="h-[26px] w-[26px] flex items-center justify-center rounded-md text-fg/55 hover:text-fg/90 hover:bg-overlay/[0.09] transition-all"
      >
        <svg xmlns="http://www.w3.org/2000/svg" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 0 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 0 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 0 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 0 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 0 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 0 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 0 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 0 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/></svg>
      </button>
      <div class="relative">
        <button
          onclick={() => (showMoreMenu = !showMoreMenu)}
          aria-label="More options"
          class="h-[26px] w-[26px] flex items-center justify-center rounded-md text-fg/55 hover:text-fg/90 hover:bg-overlay/[0.09] transition-all"
        >
          <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="currentColor" stroke="none">
            <circle cx="12" cy="5" r="1.6"/><circle cx="12" cy="12" r="1.6"/><circle cx="12" cy="19" r="1.6"/>
          </svg>
        </button>
        {#if showMoreMenu}
          <!-- svelte-ignore a11y_no_static_element_interactions -->
          <div role="menu" tabindex="-1"
            class="absolute right-0 top-[30px] w-44 bg-raised border border-overlay/[0.14] rounded-xl shadow-2xl shadow-black/70 z-50 py-1.5"
            onmouseleave={() => (showMoreMenu = false)}>
            <button onclick={() => { showMoreMenu=false; openExportModal(); }}   class="menu-item">
              <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M19 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h11l5 5v11a2 2 0 0 1-2 2z"/><polyline points="17 21 17 13 7 13 7 21"/><polyline points="7 3 7 8 15 8"/></svg>
              Backup
            </button>
            <button onclick={() => { showMoreMenu=false; openImportModal(); }}   class="menu-item">
              <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/></svg>
              Restore
            </button>
            <button onclick={() => { showMoreMenu=false; exportAllTxt(); }}      class="menu-item">
              <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/></svg>
              Export All (.txt)
            </button>
            <div class="h-px bg-overlay/[0.05] my-1 mx-3"></div>
            <button onclick={() => { showMoreMenu=false; loadShortcuts(); showHelpModal=true; }} class="menu-item">
              <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="10"/><path d="M9.09 9a3 3 0 0 1 5.83 1c0 2-3 3-3 3"/><line x1="12" y1="17" x2="12.01" y2="17"/></svg>
              Help
            </button>
            <button onclick={() => { showMoreMenu=false; showAboutModal=true; }} class="menu-item">
              <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="10"/><line x1="12" y1="16" x2="12" y2="12"/><line x1="12" y1="8" x2="12.01" y2="8"/></svg>
              About
            </button>
          </div>
        {/if}
      </div>
    </div>
  </header>

  <!-- ── Banners ───────────────────────────────────────── -->
  {#if updateAvailable}
    <div class="mx-3 mt-2 flex items-center justify-between rounded-lg bg-[#AEB291]/[0.07] border border-[#AEB291]/[0.15] px-3 py-2">
      <p class="text-[11px] text-fg/50">
        Clipora <span class="font-semibold text-fg/80">v{latestVersion}</span> is available
      </p>
      <div class="flex items-center gap-3 shrink-0">
        <button onclick={openUpdateDownload} class="text-[11px] font-semibold text-[#AEB291] hover:text-fg transition-colors">Download update →</button>
        <button onclick={dismissUpdateNotice} aria-label="Dismiss" class="text-fg/25 hover:text-fg/60 transition-colors">
          <svg xmlns="http://www.w3.org/2000/svg" width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>
        </button>
      </div>
    </div>
  {/if}

  {#if currentPlatform === "macos" && !macAccessibilityGranted}
    <div class="mx-3 mt-2 rounded-lg border border-[#FF8A3D]/[0.18] bg-[#FF8A3D]/[0.05] px-3 py-2.5">
      <div class="flex items-start justify-between gap-3">
        <div>
          <p class="text-[12px] font-semibold text-fg/75">Accessibility permission needed</p>
          <p class="mt-0.5 text-[11px] text-fg/35 leading-relaxed">Enable <span class="text-fg/60 font-medium">Clipora</span> in System Settings → Privacy & Security → Accessibility.</p>
        </div>
        <div class="flex shrink-0 items-center gap-1.5 mt-0.5">
          <button onclick={refreshMacAccessibilityStatus} disabled={checkingMacAccessibility}
            class="h-6 px-2.5 rounded-md border border-overlay/[0.1] bg-overlay/[0.05] text-[11px] font-medium text-fg/50 hover:text-fg/80 transition-colors">
            {checkingMacAccessibility ? "…" : "Refresh"}
          </button>
          <button onclick={openMacAccessibilitySettings}
            class="h-6 px-2.5 rounded-md bg-[#FF8A3D] text-[11px] font-semibold text-black hover:bg-[#ff9a56] transition-colors">
            Open Settings
          </button>
        </div>
      </div>
    </div>
  {/if}

  <!-- ── Body ──────────────────────────────────────────── -->
  <div class="flex flex-1 overflow-hidden min-w-0">

    <!-- ── Sidebar ──────────────────────────────────── -->
    <aside class="w-[196px] shrink-0 flex flex-col border-r border-overlay/[0.09] bg-overlay/[0.015]">

      <div class="flex items-center gap-2 px-3.5 pt-4 pb-3">
        <div class="relative w-[22px] h-[22px] rounded-[7px] bg-[#14161D] shrink-0" aria-hidden="true">
          <span class="absolute left-[4px] bottom-[4px] w-[9px] h-[6px] rounded-[1.5px] bg-[#AEB291]"></span>
          <span class="absolute left-[6px] bottom-[5.5px] w-[9px] h-[6px] rounded-[1.5px] bg-[#EDE7DC]"></span>
          <span class="absolute left-[8px] bottom-[7px] w-[9px] h-[6px] rounded-[1.5px] bg-[#FF8A3D]"></span>
        </div>
        <span class="text-[13px] font-semibold tracking-tight text-fg/85">Clipora</span>
      </div>

      <div class="px-3.5 pb-1">
        <span class="text-[9px] font-semibold uppercase tracking-[0.12em] text-fg/38">Main</span>
      </div>
      <nav class="px-2 space-y-px mb-3">
        <!-- Clips -->
        <button
          class="w-full flex items-center gap-2.5 pl-3 pr-2 py-[7px] rounded-lg text-[13px] transition-all {activeView === 'clips' ? 'text-fg font-medium bg-overlay/[0.07]' : 'text-fg/52 hover:text-fg/80 hover:bg-overlay/[0.05]'}"
          onclick={() => { activeView = "clips"; }}
        >
          <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="{activeView === 'clips' ? 'text-[#FF8A3D]' : 'text-fg/38'}">
            <rect x="9" y="9" width="13" height="13" rx="2" ry="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/>
          </svg>
          <span class="flex-1 min-w-0 truncate text-left">Clips</span>
          {#if sidebarCounts.all > 0}
            <span class="text-[10px] text-fg/32 tabular-nums shrink-0">{sidebarCounts.all}</span>
          {/if}
        </button>

        <!-- Paste stack -->
        <button
          class="w-full flex items-center gap-2.5 pl-3 pr-2 py-[7px] rounded-lg text-[13px] transition-all {activeView === 'pasteStack' ? 'text-fg font-medium bg-overlay/[0.07]' : 'text-fg/52 hover:text-fg/80 hover:bg-overlay/[0.05]'}"
          onclick={() => { activeView = "pasteStack"; loadStack(); }}
        >
          <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="{activeView === 'pasteStack' ? 'text-fg/80' : 'text-fg/38'}">
            <polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 17 12 22 22 17"/><polyline points="2 12 12 17 22 12"/>
          </svg>
          <span class="flex-1 min-w-0 truncate text-left">Paste stack</span>
          {#if pasteStack.length > 0}
            <span class="text-[10px] text-fg/32 tabular-nums shrink-0">{pasteStack.length}</span>
          {/if}
        </button>

        <!-- Snippets -->
        <button
          class="w-full flex items-center gap-2.5 pl-3 pr-2 py-[7px] rounded-lg text-[13px] transition-all {activeView === 'snippets' ? 'text-fg font-medium bg-overlay/[0.07]' : 'text-fg/52 hover:text-fg/80 hover:bg-overlay/[0.05]'}"
          onclick={() => { activeView = "snippets"; editSnippetId = null; loadSnippets(); }}
        >
          <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="{activeView === 'snippets' ? 'text-fg/80' : 'text-fg/38'}">
            <polyline points="16 18 22 12 16 6"/><polyline points="8 6 2 12 8 18"/>
          </svg>
          <span class="flex-1 min-w-0 truncate text-left">Snippets</span>
        </button>
      </nav>

      <!-- Groups section -->
      <div class="flex items-center justify-between px-3 pb-1.5 pt-1">
        <span class="text-[9px] font-semibold uppercase tracking-[0.12em] text-fg/38">Groups</span>
        <button onclick={() => (isViewingGroups = true)} class="text-fg/38 hover:text-[#AEB291] transition-colors" title="Manage groups">
          <svg xmlns="http://www.w3.org/2000/svg" width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>
        </button>
      </div>

      <div class="flex-1 overflow-y-auto custom-scrollbar px-2 pb-3 space-y-px">
        {#each groups as group}
          <div class="group/g relative flex items-center rounded-lg {selectedGroup === group ? 'bg-overlay/[0.07]' : ''}">
            {#if editingGroup === group}
              <input type="text" bind:value={editGroupName}
                class="flex-1 bg-transparent text-[13px] pl-3 pr-2 py-1.5 focus:outline-none text-fg border-b border-[#AEB291]/25"
                onblur={renameGroup}
                onkeydown={(e) => { if (e.key === "Enter") renameGroup(); if (e.key === "Escape") editingGroup = null; }} />
            {:else}
              <button
                class="flex-1 min-w-0 flex items-center gap-2.5 pl-3 pr-1 py-1.5 text-[13px] truncate transition-colors {selectedGroup === group ? 'text-fg font-medium' : 'text-fg/52 hover:text-fg/80'}"
                onclick={() => { selectedGroup = group; activeView = "clips"; }}
              >
                <span class="w-[7px] h-[7px] rounded-full shrink-0" style="background:{groupDotColor(group)}" aria-hidden="true"></span>
                <span class="block truncate flex-1 text-left">{group}</span>
                {#if sidebarCounts.groups[group] !== undefined && sidebarCounts.groups[group] > 0}
                  <span class="text-[10px] text-fg/30 tabular-nums ml-1.5 shrink-0">{sidebarCounts.groups[group]}</span>
                {/if}
              </button>
              <div class="flex opacity-0 group-hover/g:opacity-100 pr-0.5 gap-px transition-opacity">
                <button onclick={() => { editingGroup = group; editGroupName = group; }} class="p-1 text-fg/38 hover:text-fg/80 rounded transition-colors" title="Rename">
                  <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M11 4H4a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7"/><path d="M18.5 2.5a2.121 2.121 0 0 1 3 3L12 15l-4 1 1-4 9.5-9.5z"/></svg>
                </button>
                <button onclick={() => exportGroup(group)} class="p-1 text-fg/38 hover:text-fg/80 rounded transition-colors" title="Export">
                  <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/></svg>
                </button>
                <button onclick={() => deleteGroup(group)} class="p-1 text-fg/38 hover:text-[#FF8A3D] rounded transition-colors" title="Delete">
                  <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/></svg>
                </button>
              </div>
            {/if}
          </div>
        {/each}
      </div>
    </aside>

    <!-- ── Main area ──────────────────────────────────── -->
    <main class="flex-1 min-w-0 flex flex-col bg-app">
    {#if activeView === "clips"}

      <!-- Header: title, search, type-filter pills, view toggle -->
      <div class="px-4 pt-4 pb-2.5 border-b border-overlay/[0.07]">
        <div class="flex items-start justify-between gap-3 mb-3">
          <div class="min-w-0">
            <h1 class="text-[17px] font-semibold tracking-tight text-fg/90 leading-tight">Clips</h1>
            <p class="text-[11.5px] text-fg/35 mt-0.5">Everything you copy, searchable and ready to reuse.</p>
          </div>
          <div class="flex items-center gap-2 shrink-0">
            <div class="relative">
              <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" class="absolute left-2.5 top-1/2 -translate-y-1/2 text-fg/35 pointer-events-none">
                <circle cx="11" cy="11" r="8"/><line x1="21" y1="21" x2="16.65" y2="16.65"/>
              </svg>
              <input type="text" bind:this={searchInput} bind:value={searchQuery}
                placeholder={selectedGroup ? `Search in ${selectedGroup}…` : "Search clips…"}
                class="w-[180px] bg-overlay/[0.05] border border-overlay/[0.1] rounded-lg pl-8 pr-3 py-[7px] text-[12.5px] text-fg/85 focus:outline-none focus:bg-overlay/[0.07] focus:border-overlay/[0.18] transition-all placeholder:text-fg/30" />
            </div>
            {#if selectedGroup}
              <div class="flex items-center gap-1.5 shrink-0 rounded-full bg-overlay/[0.06] border border-overlay/[0.08] px-2.5 py-1">
                <span class="text-[11px] font-medium text-[#AEB291]">{selectedGroup}</span>
                <button onclick={() => (selectedGroup = null)} aria-label="Clear filter" class="text-fg/25 hover:text-fg/60 transition-colors leading-none">
                  <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>
                </button>
              </div>
            {/if}
          </div>
        </div>

        <div class="flex items-center justify-between gap-2">
          <div class="flex items-center gap-1 flex-wrap min-w-0">
            {#each ([
              { key: "all", label: "All", count: typeCounts.all },
              { key: "text", label: "Text", count: typeCounts.text },
              { key: "link", label: "Links", count: typeCounts.link },
              { key: "image", label: "Images", count: typeCounts.image },
              { key: "files", label: "Files", count: typeCounts.files },
              { key: "code", label: "Code", count: typeCounts.code },
            ] as const) as f}
              {#if f.key === "all" || f.count > 0}
                <button
                  onclick={() => (typeFilter = f.key)}
                  class="h-[26px] px-2.5 rounded-md text-[12px] font-medium transition-all flex items-center gap-1.5 border {typeFilter === f.key ? 'bg-overlay/[0.09] text-fg/85 border-overlay/[0.12]' : 'text-fg/40 hover:text-fg/65 border-transparent'}"
                >
                  {f.label}
                  {#if f.count > 0}<span class="text-[10px] {typeFilter === f.key ? 'text-fg/40' : 'text-fg/25'}">{f.count}</span>{/if}
                </button>
              {/if}
            {/each}
          </div>
          <div class="flex items-center gap-0.5 shrink-0 rounded-md border border-overlay/[0.1] p-0.5">
            <button onclick={() => setListViewMode("list")} aria-label="List view" title="List view" class="h-[22px] w-[22px] flex items-center justify-center rounded transition-all {listViewMode === 'list' ? 'bg-overlay/[0.09] text-fg/80' : 'text-fg/35 hover:text-fg/60'}">
              <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="3" y1="6" x2="21" y2="6"/><line x1="3" y1="12" x2="21" y2="12"/><line x1="3" y1="18" x2="21" y2="18"/></svg>
            </button>
            <button onclick={() => setListViewMode("grid")} aria-label="Grid view" title="Grid view" class="h-[22px] w-[22px] flex items-center justify-center rounded transition-all {listViewMode === 'grid' ? 'bg-overlay/[0.09] text-fg/80' : 'text-fg/35 hover:text-fg/60'}">
              <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect x="3" y="14" width="7" height="7" rx="1"/><rect x="14" y="14" width="7" height="7" rx="1"/></svg>
            </button>
          </div>
        </div>
      </div>

      <!-- ── Item list with sections ─────────────────── -->
      <div class="flex-1 overflow-y-auto custom-scrollbar px-3 pb-3" bind:this={container}>

        {#if displayHistory.length === 0}
          <!-- ── Empty state / onboarding ── -->
          <div class="flex flex-col items-center justify-center h-full py-16 text-center max-w-xs mx-auto">
            <div class="w-16 h-16 rounded-2xl bg-overlay/[0.03] border border-overlay/[0.06] flex items-center justify-center mb-5 text-fg/15">
              <svg xmlns="http://www.w3.org/2000/svg" width="28" height="28" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">
                <rect x="9" y="9" width="13" height="13" rx="2" ry="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/>
              </svg>
            </div>
            {#if searchQuery}
              <p class="text-[14px] font-medium text-fg/30">No results for "{searchQuery}"</p>
              <p class="text-[12px] text-fg/18 mt-1.5">Try a different search term</p>
            {:else if selectedGroup}
              <p class="text-[14px] font-medium text-fg/30">Nothing in "{selectedGroup}"</p>
              <p class="text-[12px] text-fg/18 mt-1.5">Copy something, then assign it to this group</p>
            {:else}
              <p class="text-[14px] font-medium text-fg/35">Your clipboard is empty</p>
              <p class="text-[12px] text-fg/20 mt-2 leading-relaxed">
                Start copying text anywhere and it'll appear here automatically.
              </p>
              <div class="mt-5 space-y-2 w-full text-left">
                <div class="flex items-center gap-3 p-3 bg-overlay/[0.03] rounded-xl border border-overlay/[0.05]">
                  <kbd class="kbd px-2 py-1 text-[10px] shrink-0">{globalLabels.open_popup}</kbd>
                  <span class="text-[11px] text-fg/30">Open quick popup anywhere</span>
                </div>
                <div class="flex items-center gap-3 p-3 bg-overlay/[0.03] rounded-xl border border-overlay/[0.05]">
                  <kbd class="kbd px-2 py-1 text-[10px] shrink-0">{modKey}+1-9</kbd>
                  <span class="text-[11px] text-fg/30">Instantly copy by position</span>
                </div>
                <div class="flex items-center gap-3 p-3 bg-overlay/[0.03] rounded-xl border border-overlay/[0.05]">
                  <div class="w-[26px] h-[18px] bg-[#FF8A3D] rounded flex items-center justify-center shrink-0">
                    <svg xmlns="http://www.w3.org/2000/svg" width="9" height="9" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>
                  </div>
                  <span class="text-[11px] text-fg/30">Add items manually with Add</span>
                </div>
              </div>
            {/if}
          </div>

        {:else if listViewMode === "grid"}

          <!-- ── Grid view ── -->
          <div class="grid grid-cols-3 gap-2 pt-1">
            {#each displayHistory as item, index}
              {@const urlInfo = parseUrl(item.raw_content)}
              {@const codeLang = !urlInfo ? detectCodeLang(item.raw_content) : null}
              {@const t = typeInfo(item, urlInfo, codeLang)}
              {@const isSelected = selectedIndex === index}
              <button
                class="group/tile relative flex flex-col text-left rounded-xl border p-2.5 h-[120px] transition-all {isSelected ? 'border-[#FF8A3D]/40 bg-[#FF8A3D]/[0.06]' : 'border-overlay/[0.08] hover:border-overlay/[0.16] hover:bg-overlay/[0.03]'}"
                onclick={() => copyItem(item, index)}
              >
                <div class="flex items-center justify-between mb-1.5 shrink-0">
                  <span class="pill {t.cls}">{t.label}</span>
                  {#if item.is_permanent}
                    <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10" viewBox="0 0 24 24" fill="currentColor" stroke="none" class="text-[#D9A94F]/80 shrink-0"><path d="M5 17h14v-1.76a2 2 0 0 0-1.11-1.79l-1.78-.9A2 2 0 0 1 15 10.76V6a3 3 0 0 0-3-3 3 3 0 0 0-3 3v4.76a2 2 0 0 1-1.11 1.79l-1.78.9A2 2 0 0 0 5 15.24Z"/></svg>
                  {/if}
                </div>
                <div class="flex-1 min-w-0 overflow-hidden">
                  {#if item.content_type === "image" && thumbCache[item.id]}
                    <img src={thumbCache[item.id]} alt="" class="w-full h-full object-cover rounded-md" />
                  {:else}
                    <p class="text-[11.5px] text-fg/65 leading-snug line-clamp-4 break-words {item.content_type === 'code' ? 'font-mono' : ''}">
                      {item.is_sensitive ? "••••••••" : clipPreview(item.raw_content, item.content_type)}
                    </p>
                  {/if}
                </div>
                <span class="text-[9.5px] text-fg/28 mt-1 shrink-0">{relativeTime(item.created_at)}</span>
              </button>
            {/each}
          </div>

        {:else}

          <!-- ── Column header ── -->
          <div class="flex items-center h-7 mb-1 border-b border-overlay/[0.07] text-[10px] font-semibold tracking-[0.04em] uppercase text-fg/26">
            <span class="flex-1">Content</span>
            <span class="hidden sm:block w-16 shrink-0">Type</span>
            <span class="hidden sm:block w-16 shrink-0 text-right">Copied</span>
          </div>

          <!-- ── PINNED section ── -->
          {#if groupedHistory.pinned.length > 0}
            <div class="section-header text-fg/32">
              <svg xmlns="http://www.w3.org/2000/svg" width="9" height="9" viewBox="0 0 24 24" fill="currentColor" stroke="none" class="text-[#D9A94F]/80"><path d="M5 17h14v-1.76a2 2 0 0 0-1.11-1.79l-1.78-.9A2 2 0 0 1 15 10.76V6a3 3 0 0 0-3-3 3 3 0 0 0-3 3v4.76a2 2 0 0 1-1.11 1.79l-1.78.9A2 2 0 0 0 5 15.24Z"/></svg>
              Pinned
            </div>
            <div class="mb-3">
              {#each groupedHistory.pinned as {item, index}}
                {@const urlInfo = parseUrl(item.raw_content)}
                {@const codeLang = !urlInfo ? detectCodeLang(item.raw_content) : null}
                {@const t = typeInfo(item, urlInfo, codeLang)}
                {@const isFlashing = flashingItemId === item.id}
                {@const isSelected = selectedIndex === index}
                <div
                  class="clip-row {isFlashing ? '!bg-green-500/[0.08]' : isSelected ? 'selected' : ''}"
                  onclick={() => { selectedIndex = index; }}
                  onkeydown={(e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); copyItem(item, index); } }}
                  role="button" tabindex="0" data-index={index}
                >
                  <div class="flex-1 min-w-0">
                    {@render cardContent(item, urlInfo, codeLang, isSelected)}
                    {@render cardMeta(item, isSelected, index)}
                  </div>
                  <span class="hidden sm:flex w-16 shrink-0 pt-0.5"><span class="pill {t.cls}">{t.label}</span></span>
                  <span class="hidden sm:block w-16 shrink-0 text-right text-[11px] text-fg/32 pt-1.5">{relativeTime(item.created_at)}</span>
                </div>
              {/each}
            </div>
          {/if}

          <!-- ── Time sections ── -->
          {#each ([
            { key: "today",     label: "Today",     items: groupedHistory.today,     headerColor: "text-fg/50" },
            { key: "yesterday", label: "Yesterday", items: groupedHistory.yesterday, headerColor: "text-fg/40" },
            { key: "thisWeek",  label: "This Week",  items: groupedHistory.thisWeek,  headerColor: "text-fg/32" },
            { key: "older",     label: "Earlier",   items: groupedHistory.older,     headerColor: "text-fg/26" },
          ]) as section}
            {#if section.items.length > 0}
              <div class="section-header {section.headerColor}">
                {section.label}
              </div>
              <div class="mb-3">
                {#each section.items as {item, index}}
                  {@const urlInfo = parseUrl(item.raw_content)}
                  {@const codeLang = !urlInfo ? detectCodeLang(item.raw_content) : null}
                  {@const t = typeInfo(item, urlInfo, codeLang)}
                  {@const isFlashing = flashingItemId === item.id}
                  {@const isSelected = selectedIndex === index}
                  <div
                    class="clip-row {isFlashing ? '!bg-green-500/[0.08]' : isSelected ? 'selected' : ''}"
                    onclick={() => copyItem(item, index)}
                    onkeydown={(e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); copyItem(item, index); } }}
                    role="button" tabindex="0" data-index={index}
                  >
                    <div class="flex-1 min-w-0">
                      {@render cardContent(item, urlInfo, codeLang, isSelected)}
                      {@render cardMeta(item, isSelected, index)}
                    </div>
                    <span class="hidden sm:flex w-16 shrink-0 pt-0.5"><span class="pill {t.cls}">{t.label}</span></span>
                    <span class="hidden sm:block w-16 shrink-0 text-right text-[11px] text-fg/32 pt-1.5">{relativeTime(item.created_at)}</span>
                  </div>
                {/each}
              </div>
            {/if}
          {/each}
        {/if}
      </div>

    {:else if activeView === "pasteStack"}

      <div class="px-4 pt-4 pb-2.5 border-b border-overlay/[0.07] flex items-center justify-between">
        <div>
          <h1 class="text-[17px] font-semibold tracking-tight text-fg/90 leading-tight">Paste Stack</h1>
          <p class="text-[11.5px] text-fg/35 mt-0.5">Queue items, then paste them one after another, in order.</p>
        </div>
        {#if pasteStack.length > 0}
          <button onclick={clearStack} class="text-[12px] font-medium text-fg/40 hover:text-[#FF8A3D] transition-colors">Clear all</button>
        {/if}
      </div>
      <div class="flex-1 overflow-y-auto custom-scrollbar px-3 py-3">
        {#if pasteStack.length === 0}
          <div class="flex flex-col items-center justify-center h-full py-16 text-center max-w-xs mx-auto">
            <p class="text-[14px] font-medium text-fg/30">Stack is empty</p>
            <p class="text-[12px] text-fg/18 mt-1.5 leading-relaxed">Use the stack icon on any clip, or press <kbd class="kbd px-1.5 py-0.5 text-[10px]">{globalLabels.copy_stack}</kbd> in any app to queue your selection.</p>
          </div>
        {:else}
          <div class="space-y-1">
            {#each pasteStack as item, i}
              <div class="flex items-center gap-3 px-3 py-2.5 rounded-lg hover:bg-overlay/[0.04] group/stk">
                <span class="w-5 shrink-0 text-[11px] font-mono text-fg/30 text-right">{i + 1}</span>
                <span class="flex-1 min-w-0 truncate text-[13px] text-fg/75">{stackItemLabel(item)}</span>
                <button onclick={() => removeFromStack(item.id)} aria-label="Remove" class="shrink-0 opacity-0 group-hover/stk:opacity-100 text-fg/30 hover:text-[#FF8A3D] transition-all p-1">
                  <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>
                </button>
              </div>
            {/each}
          </div>
        {/if}
      </div>
      <div class="px-4 py-2.5 border-t border-overlay/[0.07] bg-overlay/[0.02]">
        <p class="text-[11px] text-fg/40 leading-relaxed"><kbd class="kbd px-1.5 py-0.5 text-[10px]">{globalLabels.copy_stack}</kbd> queues your selection · <kbd class="kbd px-1.5 py-0.5 text-[10px]">{globalLabels.paste_stack}</kbd> pastes the next item, in order.</p>
      </div>

    {:else if activeView === "snippets"}

      <div class="px-4 pt-4 pb-2.5 border-b border-overlay/[0.07] flex items-center justify-between">
        <div>
          <h1 class="text-[17px] font-semibold tracking-tight text-fg/90 leading-tight">Snippets</h1>
          <p class="text-[11.5px] text-fg/35 mt-0.5">Reusable text with smart variables.</p>
        </div>
        {#if editSnippetId === null}
          <button onclick={startNewSnippet} class="flex items-center gap-1.5 h-[28px] px-3 rounded-md text-[12px] font-semibold text-black bg-[#FF8A3D] hover:bg-[#ff9a56] transition-all">
            <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>
            New snippet
          </button>
        {/if}
      </div>
      <div class="flex-1 overflow-y-auto custom-scrollbar px-4 py-3">
        {#if editSnippetId !== null}
          <!-- Editor -->
          <div class="max-w-md space-y-3">
            <div>
              <label for="snip-name" class="modal-field-label">Name</label>
              <input id="snip-name" type="text" bind:value={editSnippetName} placeholder="e.g. Meeting notes" class="modal-input w-full" />
            </div>
            <div>
              <label for="snip-body" class="modal-field-label">Body</label>
              <textarea id="snip-body" bind:value={editSnippetBody} rows="6" placeholder="Type your snippet… use variables below" class="modal-input w-full resize-none font-mono text-[12px]"></textarea>
            </div>
            <div class="p-2.5 bg-overlay/[0.03] rounded-lg border border-overlay/[0.05]">
              <p class="text-[10px] text-fg/40 leading-relaxed">Variables: <span class="text-[#AEB291]/80 font-mono">&lbrace;&lbrace;clipboard&rbrace;&rbrace; &lbrace;&lbrace;date&rbrace;&rbrace; &lbrace;&lbrace;time&rbrace;&rbrace; &lbrace;&lbrace;datetime&rbrace;&rbrace; &lbrace;&lbrace;date:%d %b %Y&rbrace;&rbrace; &lbrace;&lbrace;uuid&rbrace;&rbrace; &lbrace;&lbrace;input:Name&rbrace;&rbrace;</span></p>
            </div>
            <div class="flex justify-end gap-2 pt-1">
              <button onclick={cancelSnippetEdit} class="btn-ghost">Cancel</button>
              <button onclick={saveSnippet} class="btn-primary">Save</button>
            </div>
          </div>
        {:else if snippets.length === 0}
          <div class="flex flex-col items-center justify-center h-full py-16 text-center max-w-xs mx-auto">
            <p class="text-[14px] font-medium text-fg/30">No snippets yet</p>
            <p class="text-[12px] text-fg/18 mt-1.5">Create one to reuse text with variables.</p>
          </div>
        {:else}
          <div class="space-y-1 max-w-lg">
            {#each snippets as s}
              <div class="group/snip flex items-center gap-2 p-2.5 rounded-lg hover:bg-overlay/[0.04]">
                <div class="min-w-0 flex-1">
                  <div class="text-[13px] font-medium text-fg/80 truncate">{s.name}</div>
                  <div class="text-[11px] text-fg/35 truncate">{s.body}</div>
                </div>
                <div class="flex items-center gap-1 shrink-0">
                  <button onclick={() => useSnippet(s)} class="px-2.5 py-1 rounded-md text-[11px] font-semibold bg-[#FF8A3D] text-black hover:bg-[#ff9a56] transition-colors">Use</button>
                  <button onclick={() => startEditSnippet(s)} aria-label="Edit" class="p-1.5 rounded-md text-fg/40 hover:text-fg/80 hover:bg-overlay/[0.07] transition-all">
                    <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M11 4H4a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7"/><path d="M18.5 2.5a2.121 2.121 0 0 1 3 3L12 15l-4 1 1-4 9.5-9.5z"/></svg>
                  </button>
                  <button onclick={() => removeSnippet(s.id)} aria-label="Delete" class="p-1.5 rounded-md text-fg/40 hover:text-[#FF8A3D] hover:bg-[#FF8A3D]/[0.1] transition-all">
                    <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/></svg>
                  </button>
                </div>
              </div>
            {/each}
          </div>
        {/if}
      </div>

    {/if}
    </main>
  </div><!-- end body -->

</div><!-- end root -->

<!-- ══════════════════════════════════════════════
     SNIPPETS (reusable card sections)
══════════════════════════════════════════════ -->

{#snippet cardContent(item: ClipboardItem, urlInfo: {domain:string;path:string}|null, codeLang: string|null, isSelected: boolean)}
  <div class="flex items-start gap-2 min-w-0">
    <div class="min-w-0 flex-1">

      {#if item.content_type === "image"}
        <!-- Image item: thumbnail -->
        {#if thumbCache[item.id]}
          <img src={thumbCache[item.id]} alt="Clipboard contents" class="max-h-28 max-w-full rounded-lg border border-overlay/[0.08] object-contain bg-black/20" />
        {:else}
          <div class="flex items-center gap-2 text-fg/40 text-[12px] py-3">
            <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="3" width="18" height="18" rx="2" ry="2"/><circle cx="8.5" cy="8.5" r="1.5"/><polyline points="21 15 16 10 5 21"/></svg>
            Image
          </div>
        {/if}

      {:else if item.content_type === "files"}
        <!-- File selection: image files show a thumbnail, others an extension badge -->
        <div class="flex flex-col gap-2">
          {#each parseFiles(item.raw_content) as f}
            <div class="flex items-center gap-2.5 min-w-0" title={f}>
              {#if isImagePath(f) && fileThumbCache[f]}
                <img src={fileThumbCache[f]} alt="" class="h-14 w-14 rounded-md object-cover border border-overlay/[0.08] shrink-0 bg-black/20" />
              {:else}
                <span class="flex items-center justify-center h-14 w-14 rounded-md bg-overlay/[0.05] border border-overlay/[0.08] text-[10px] font-bold uppercase tracking-wide text-[#AEB291]/85 shrink-0">{fileExt(f)}</span>
              {/if}
              <span class="text-[13px] text-fg/70 truncate">{baseName(f)}</span>
            </div>
          {/each}
        </div>

      {:else if item.is_sensitive}
        <!-- Sensitive item: encrypted at rest, masked until revealed -->
        {#if item.description}
          <p class="text-[10px] font-semibold text-[#AEB291]/70 truncate mb-1">{item.description}</p>
        {/if}
        {#if revealedCache[item.id] !== undefined}
          <p class="text-[13px] text-fg/80 font-mono break-all whitespace-pre-wrap {expandedItems.includes(item.id) ? '' : 'line-clamp-3'}">{revealedCache[item.id]}</p>
          <button onclick={(e) => { e.stopPropagation(); hideRevealed(item.id); }} class="mt-1 inline-flex items-center gap-1 text-[10px] font-semibold text-[#FF8A3D]/80 hover:text-[#FF8A3D] transition-colors">
            <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19m-6.72-1.07a3 3 0 1 1-4.24-4.24"/><line x1="1" y1="1" x2="23" y2="23"/></svg>
            Hide
          </button>
        {:else}
          <div class="flex items-center gap-2.5 py-0.5">
            <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="text-amber-400/70 shrink-0"><rect x="3" y="11" width="18" height="11" rx="2" ry="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/></svg>
            <span class="text-[15px] tracking-[0.3em] text-fg/40 select-none font-mono leading-none">••••••••</span>
            <button onclick={(e) => { e.stopPropagation(); revealItem(item); }} class="text-[10px] font-semibold text-[#FF8A3D]/80 hover:text-[#FF8A3D] transition-colors">Reveal</button>
          </div>
        {/if}

      {:else if item.description}
        <!-- content is primary; description is a small secondary label -->
        <p class="text-[13px] text-fg/80 {expandedItems.includes(item.id) ? '' : 'line-clamp-2'} leading-relaxed break-words mb-1">{item.raw_content}</p>
        <p class="text-[10px] text-fg/30 truncate">{item.description}</p>

      {:else if urlInfo}
        <!-- URL item: domain = small context label, path = primary content -->
        <div class="flex items-center gap-1.5 mb-1.5">
          <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="text-[#AEB291]/62 shrink-0">
            <circle cx="12" cy="12" r="10"/><line x1="2" y1="12" x2="22" y2="12"/><path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z"/>
          </svg>
          <span class="text-[10px] font-semibold text-[#AEB291]/78 uppercase tracking-wider">{urlInfo.domain}</span>
        </div>
        <p class="text-[13px] text-fg/75 {urlInfo.path ? 'break-all line-clamp-2' : 'font-medium truncate'} leading-relaxed">
          {urlInfo.path || urlInfo.domain}
        </p>

      {:else if codeLang}
        <!-- Code item: language badge + monospace content -->
        <div class="flex items-center gap-2 mb-1.5">
          <span class="text-[9px] font-bold uppercase tracking-widest px-1.5 py-0.5 rounded bg-[#AEB291]/[0.12] text-[#AEB291]/80 border border-[#AEB291]/[0.22]">{codeLang}</span>
        </div>
        <p class="text-[12px] text-fg/60 font-mono leading-relaxed break-all {expandedItems.includes(item.id) ? '' : 'line-clamp-3'} bg-overlay/[0.02] rounded-lg px-2.5 py-2">
          {clipPreview(item.raw_content, item.content_type)}
        </p>

      {:else}
        <!-- Regular text -->
        <p class="text-[13px] text-fg/70 leading-relaxed break-words whitespace-pre-wrap {expandedItems.includes(item.id) ? '' : 'line-clamp-3'}">
          {clipPreview(item.raw_content, item.content_type)}
        </p>
      {/if}

      {#if item.raw_content.split('\n').length > 3 || item.raw_content.length > 250}
        <button
          onclick={(e) => {
            e.stopPropagation();
            expandedItems = expandedItems.includes(item.id)
              ? expandedItems.filter(id => id !== item.id)
              : [...expandedItems, item.id];
          }}
          class="text-[10px] text-fg/20 hover:text-fg/45 mt-1 transition-colors"
        >{expandedItems.includes(item.id) ? 'Show less' : 'Show more'}</button>
      {/if}
    </div>

    <!-- Action trio (hover / selected) -->
    <div class="flex items-center gap-0.5 shrink-0 self-start transition-opacity {isSelected ? 'opacity-100' : 'opacity-0 group-hover/card:opacity-100'}">
      <button class="p-1.5 rounded-lg transition-all hover:bg-overlay/[0.07] text-fg/40 hover:text-[#FF8A3D]"
        onclick={(e) => { e.stopPropagation(); addToStack(item); }} title="Add to paste stack ({namedShortcuts.addToStack})">
        <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 17 12 22 22 17"/><polyline points="2 12 12 17 22 12"/></svg>
      </button>
      {#if item.content_type !== "image" && item.content_type !== "files" && !item.is_sensitive}
        <button class="p-1.5 rounded-lg transition-all text-fg/40 hover:text-[#AEB291] hover:bg-overlay/[0.07]"
          onclick={(e) => { e.stopPropagation(); copyAsTarget = item; }} title="Copy as…">
          <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M12 20h9"/><path d="M16.5 3.5a2.12 2.12 0 0 1 3 3L7 19l-4 1 1-4Z"/></svg>
        </button>
      {/if}
      {#if item.content_type !== "image" && item.content_type !== "files"}
        <button class="p-1.5 rounded-lg transition-all hover:bg-overlay/[0.07] {item.is_sensitive ? 'text-amber-400' : 'text-fg/40 hover:text-fg/75'}"
          onclick={(e) => { e.stopPropagation(); toggleSensitive(item); }} title={item.is_sensitive ? "Unmask & decrypt" : "Mask & encrypt"}>
          {#if item.is_sensitive}
            <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round"><rect x="3" y="11" width="18" height="11" rx="2" ry="2"/><path d="M7 11V7a5 5 0 0 1 9.9-1"/></svg>
          {:else}
            <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round"><rect x="3" y="11" width="18" height="11" rx="2" ry="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/></svg>
          {/if}
        </button>
      {/if}
      <button class="p-1.5 rounded-lg transition-all hover:bg-overlay/[0.07] {item.is_permanent ? 'text-amber-400' : 'text-fg/40 hover:text-fg/75'}"
        onclick={(e) => { e.stopPropagation(); togglePermanent(item); }} title="Pin">
        <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill={item.is_permanent ? "currentColor" : "none"} stroke="currentColor" stroke-width="2.5" stroke-linecap="round">
          <line x1="12" y1="17" x2="12" y2="22"/><path d="M5 17h14v-1.76a2 2 0 0 0-1.11-1.79l-1.78-.9A2 2 0 0 1 15 10.76V6a3 3 0 0 0-3-3 3 3 0 0 0-3 3v4.76a2 2 0 0 1-1.11 1.79l-1.78.9A2 2 0 0 0 5 15.24Z"/>
        </svg>
      </button>
      <button class="p-1.5 rounded-lg text-fg/40 hover:text-[#AEB291] hover:bg-overlay/[0.07] transition-all"
        onclick={(e) => { e.stopPropagation(); openEditModal(item); }} title="Edit">
        <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M11 4H4a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7"/><path d="M18.5 2.5a2.121 2.121 0 0 1 3 3L12 15l-4 1 1-4 9.5-9.5z"/>
        </svg>
      </button>
      <button class="p-1.5 rounded-lg text-fg/40 hover:text-fg/75 hover:bg-overlay/[0.07] transition-all"
        onclick={(e) => { e.stopPropagation(); categorizingItemId = item.id; newGroupName = ""; isCategorizing = true; }} title="Add to group">
        <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/><line x1="12" y1="11" x2="12" y2="17"/><line x1="9" y1="14" x2="15" y2="14"/>
        </svg>
      </button>
      <button class="p-1.5 rounded-lg text-fg/40 hover:text-[#FF8A3D] hover:bg-[#FF8A3D]/[0.1] transition-all"
        onclick={(e) => { e.stopPropagation(); deleteItem(item); }} title="Delete">
        <svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">
          <path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/>
        </svg>
      </button>
    </div>
  </div>
{/snippet}

{#snippet cardMeta(item: ClipboardItem, isSelected: boolean, index: number)}
  <div class="flex items-center justify-between mt-2 pt-2 border-t border-overlay/[0.07]">
    <div class="flex items-center gap-1.5 flex-wrap min-w-0">
      <!-- Group pills (user-created groups only; auto-detected tags stay internal) -->
      {#if item.groups && item.groups.length > 0}
        {#each item.groups as grp}
          <div class="inline-flex items-center rounded-full bg-overlay/[0.07] border border-overlay/[0.12] hover:border-[#AEB291]/35 transition-colors overflow-hidden">
            <button
              class="text-[9px] font-semibold uppercase tracking-wide py-0.5 pl-2 {selectedGroup === grp ? 'pr-1' : 'pr-2'} text-fg/48 hover:text-[#AEB291] transition-colors"
              onclick={(e) => { e.stopPropagation(); selectedGroup = grp; }}
            >{grp}</button>
            {#if selectedGroup === grp}
              <button
                onclick={(e) => { e.stopPropagation(); removeFromGroup(item, grp); }}
                class="pr-1.5 text-[11px] leading-none text-fg/35 hover:text-[#FF8A3D] transition-colors"
                title="Remove from group">×</button>
            {/if}
          </div>
        {/each}
      {/if}
      {#if item.is_manual}
        <span class="text-[9px] font-semibold uppercase tracking-wide py-0.5 px-2 rounded-full bg-[#FF8A3D]/[0.1] text-[#FF8A3D]/68 border border-[#FF8A3D]/[0.2]">manual</span>
      {/if}
      <!-- Relative time (mobile / narrow width only — the column shows it otherwise) -->
      <span class="sm:hidden text-[10px] text-fg/32">{relativeTime(item.created_at)}</span>
    </div>
    <!-- Copy button (the only way to copy in the main window) -->
    <button
      onclick={(e) => { e.stopPropagation(); copyItem(item, index); }}
      title="Copy"
      class="shrink-0 ml-2 p-1 rounded-md transition-all {isSelected ? 'opacity-100 text-[#FF8A3D]/80 hover:text-[#FF8A3D] hover:bg-[#FF8A3D]/[0.1]' : 'opacity-0 group-hover/card:opacity-100 text-fg/40 group-hover/card:text-fg/65 hover:bg-overlay/[0.07]'}"
    >
      <svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
        <rect x="9" y="9" width="13" height="13" rx="2" ry="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/>
      </svg>
    </button>
  </div>
{/snippet}


<!-- ══════════════════════════════════════════════
     MODALS
══════════════════════════════════════════════ -->

<!-- Export -->
{#if showExportModal}
  <div class="modal-backdrop">
    <div class="modal-box w-full max-w-sm">
      <h3 class="modal-title">Export Data</h3>
      <div class="max-h-52 overflow-y-auto custom-scrollbar mb-4 border border-overlay/[0.06] rounded-xl p-1.5 space-y-px">
        <label class="modal-check-row"><input type="checkbox" checked={exportSelectedGroups.length === 0} onchange={() => (exportSelectedGroups = [])} class="accent-[#FF8A3D]" /><span class="font-medium">All Data</span></label>
        <div class="h-px bg-overlay/[0.05]"></div>
        {#each groups as group}
          <label class="modal-check-row">
            <input type="checkbox" checked={exportSelectedGroups.includes(group)}
              onchange={(e) => { if (e.currentTarget.checked) exportSelectedGroups = [...exportSelectedGroups, group]; else exportSelectedGroups = exportSelectedGroups.filter(g => g !== group); }}
              class="accent-[#FF8A3D]" />
            <span>{group}</span>
          </label>
        {/each}
      </div>
      <div class="modal-footer">
        <button class="btn-ghost" onclick={() => (showExportModal = false)}>Cancel</button>
        <button class="btn-primary" onclick={performExport} disabled={processingIO}>{processingIO ? "Exporting…" : "Export"}</button>
      </div>
    </div>
  </div>
{/if}

<!-- Import -->
{#if showImportModal}
  <div class="modal-backdrop">
    <div class="modal-box w-full max-w-sm">
      <h3 class="modal-title">Import Data</h3>
      <div class="space-y-2 mb-5">
        {#each ([["merge","Merge","Combine with existing data"], ["replace","Replace","Overwrite all existing data"]] as const) as [val, label, desc]}
          <label class="flex items-center gap-3 p-3 border rounded-xl cursor-pointer transition-colors {importMode === val ? 'border-overlay/[0.12] bg-overlay/[0.04]' : 'border-overlay/[0.05] hover:bg-overlay/[0.03]'}">
            <input type="radio" name="importMode" value={val} bind:group={importMode} class="accent-[#FF8A3D]" />
            <div>
              <div class="text-[12px] font-semibold text-fg/70">{label}</div>
              <div class="text-[10px] text-fg/30 mt-0.5">{desc}</div>
            </div>
          </label>
        {/each}
      </div>
      <div class="modal-footer">
        <button class="btn-ghost" onclick={() => (showImportModal = false)}>Cancel</button>
        <button class="btn-primary" onclick={performImport} disabled={processingIO}>{processingIO ? "Importing…" : "Select File"}</button>
      </div>
    </div>
  </div>
{/if}

<!-- Manage Groups -->
{#if isViewingGroups}
  <div class="modal-backdrop">
    <div class="modal-box w-full max-w-lg flex flex-col max-h-[80vh]">
      <div class="px-5 py-4 border-b border-overlay/[0.06] flex justify-between items-center shrink-0">
        <div>
          <h2 class="modal-title mb-0">Manage Groups</h2>
          <p class="text-[11px] text-fg/30 mt-0.5">Create and organize your clips</p>
        </div>
        <button onclick={() => (isViewingGroups = false)} class="text-fg/25 hover:text-fg/70 transition-colors" aria-label="Close"><svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg></button>
      </div>
      <div class="p-5 border-b border-overlay/[0.05] shrink-0">
        <div class="flex items-center gap-2">
          <input type="text" bind:value={newGroupName} placeholder="New group name…" class="modal-input flex-1" onkeydown={(e) => { if (e.key === "Enter") createGroup(); }} />
          <button onclick={createGroup} class="h-9 px-4 bg-[#AEB291]/80 hover:bg-[#AEB291] text-black text-[12px] font-semibold rounded-lg transition-colors">Create</button>
        </div>
      </div>
      <div class="flex-1 overflow-y-auto custom-scrollbar p-4 space-y-1.5">
        {#each groups as group}
          <div class="flex items-center justify-between p-3 bg-overlay/[0.03] rounded-xl border border-overlay/[0.05] hover:border-overlay/[0.09] transition-all">
            <div class="flex items-center gap-3 flex-1 min-w-0">
              <div class="w-8 h-8 rounded-lg bg-overlay/[0.05] flex items-center justify-center text-[#FF8A3D]/40 shrink-0">
                <svg xmlns="http://www.w3.org/2000/svg" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/></svg>
              </div>
              {#if editingGroup === group}
                <input type="text" bind:value={editGroupName} class="flex-1 bg-overlay/[0.04] text-[13px] px-2.5 py-1.5 rounded-lg focus:outline-none text-fg/70 border border-overlay/[0.1]"
                  onblur={renameGroup} onkeydown={(e) => { if (e.key === "Enter") renameGroup(); if (e.key === "Escape") editingGroup = null; }} />
              {:else}
                <span class="text-[13px] font-medium text-fg/65 truncate">{group}</span>
              {/if}
            </div>
            <div class="flex items-center gap-1">
              <button onclick={() => { editingGroup = group; editGroupName = group; }} class="p-1.5 text-fg/25 hover:text-fg/70 hover:bg-overlay/[0.05] rounded-lg transition-all" title="Rename"><svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M11 4H4a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7"/><path d="M18.5 2.5a2.121 2.121 0 0 1 3 3L12 15l-4 1 1-4 9.5-9.5z"/></svg></button>
              <button onclick={() => exportGroup(group)} class="p-1.5 text-fg/25 hover:text-fg/70 hover:bg-overlay/[0.05] rounded-lg transition-all" title="Export"><svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/></svg></button>
              <button onclick={() => deleteGroup(group)} class="p-1.5 text-fg/25 hover:text-[#FF8A3D] hover:bg-[#FF8A3D]/[0.08] rounded-lg transition-all" title="Delete"><svg xmlns="http://www.w3.org/2000/svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/></svg></button>
            </div>
          </div>
        {:else}
          <div class="flex flex-col items-center justify-center py-10 text-center">
            <p class="text-[13px] font-medium text-fg/25">No groups yet</p>
            <p class="text-[11px] text-fg/15 mt-1">Create your first group above</p>
          </div>
        {/each}
      </div>
    </div>
  </div>
{/if}

<!-- Save to Group -->
{#if isCategorizing}
  <div class="modal-backdrop">
    <div class="modal-box w-full max-w-[260px] flex flex-col max-h-[70vh]">
      <div class="px-4 py-3 border-b border-overlay/[0.06] flex justify-between items-center shrink-0">
        <span class="text-[11px] font-semibold text-fg/40 uppercase tracking-widest">Save to Group</span>
        <button onclick={() => (isCategorizing = false)} aria-label="Close" class="text-fg/25 hover:text-fg/70 transition-colors"><svg xmlns="http://www.w3.org/2000/svg" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg></button>
      </div>
      <div class="p-2 border-b border-overlay/[0.05] shrink-0">
        <input type="text" bind:value={newGroupName} placeholder="Type or search…" class="modal-input w-full"
          onkeydown={(e) => { if (e.key === "Enter") moveItemToGroup(); if (e.key === "Escape") isCategorizing = false; }} />
      </div>
      <div class="flex-1 overflow-y-auto custom-scrollbar p-1.5 space-y-px">
        {#each groups.filter(g => g.toLowerCase().includes(newGroupName.toLowerCase())) as group}
          <button onclick={() => { newGroupName = group; moveItemToGroup(); }} class="w-full text-left px-3 py-2 text-[12px] hover:bg-overlay/[0.05] rounded-lg transition-colors flex items-center gap-2 text-fg/40 hover:text-fg/80">
            <svg xmlns="http://www.w3.org/2000/svg" width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="text-[#FF8A3D]/40 shrink-0"><path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/></svg>
            {group}
          </button>
        {/each}
        {#if newGroupName && !groups.includes(newGroupName)}
          <button onclick={moveItemToGroup} class="w-full text-left px-3 py-2 text-[12px] hover:bg-[#FF8A3D]/[0.07] rounded-lg transition-colors flex items-center gap-2 text-[#FF8A3D]/70">
            <svg xmlns="http://www.w3.org/2000/svg" width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>
            Create "{newGroupName}"
          </button>
        {/if}
      </div>
      <div class="p-2 border-t border-overlay/[0.05] flex justify-end shrink-0">
        <button onclick={moveItemToGroup} disabled={!newGroupName.trim()} class="h-7 px-4 bg-[#AEB291]/80 hover:bg-[#AEB291] text-black rounded-lg text-[11px] font-semibold transition-colors disabled:opacity-30">Save</button>
      </div>
    </div>
  </div>
{/if}

<!-- Help -->
{#if showWhatsNewModal}
  <div class="modal-backdrop" onclick={(e) => { if (e.target === e.currentTarget) showWhatsNewModal = false; }} onkeydown={(e) => { if (e.key === "Escape") showWhatsNewModal = false; }} role="dialog" aria-modal="true" tabindex="-1">
    <div class="modal-box w-full max-w-md">
      <div class="px-5 py-4 border-b border-overlay/[0.06] flex items-center justify-between">
        <div><h3 class="modal-title mb-0">What's new in v{whatsNewVersion}</h3><p class="text-[11px] text-fg/30 mt-0.5">Clipora just updated</p></div>
        <button onclick={() => (showWhatsNewModal = false)} class="text-fg/25 hover:text-fg/70 transition-colors" aria-label="Close"><svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg></button>
      </div>
      <div class="p-5 max-h-[55vh] overflow-y-auto custom-scrollbar">
        {#if whatsNewNotes}
          <p class="text-[12.5px] text-fg/65 leading-relaxed whitespace-pre-wrap">{whatsNewNotes}</p>
        {:else}
          <p class="text-[12.5px] text-fg/35">No release notes for this version.</p>
        {/if}
      </div>
      <div class="px-5 py-3 border-t border-overlay/[0.05] flex justify-end">
        <button onclick={() => (showWhatsNewModal = false)} class="btn-primary">Got it</button>
      </div>
    </div>
  </div>
{/if}

{#if showHelpModal}
  <div class="modal-backdrop" onclick={(e) => { if (e.target === e.currentTarget) showHelpModal = false; }} onkeydown={(e) => { if (e.key === "Escape") showHelpModal = false; }} role="dialog" aria-modal="true" tabindex="-1">
    <div class="modal-box w-full max-w-xl">
      <div class="px-5 py-4 border-b border-overlay/[0.06] flex items-center justify-between">
        <h3 class="modal-title mb-0">Help & Shortcuts</h3>
        <button onclick={() => (showHelpModal = false)} class="text-fg/25 hover:text-fg/70 transition-colors" aria-label="Close"><svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg></button>
      </div>
      <div class="p-5 max-h-[65vh] overflow-y-auto custom-scrollbar space-y-5">
        {#each helpSections as section}
          <div>
            <h4 class="section-label mb-2.5">{section.title}</h4>
            <div class="space-y-px">
              {#each section.items as item}
                <div class="flex items-center justify-between px-2 py-[7px] hover:bg-overlay/[0.03] rounded-lg">
                  <span class="text-[12px] text-fg/60">{item.label}</span>
                  <kbd class="kbd px-2 py-0.5 text-[10px]">{item.keys}</kbd>
                </div>
              {/each}
            </div>
          </div>
        {/each}
      </div>
      <div class="px-5 py-3 border-t border-overlay/[0.05] flex justify-end">
        <button onclick={() => (showHelpModal = false)} class="btn-primary">Got it</button>
      </div>
    </div>
  </div>
{/if}

<!-- About -->
{#if showAboutModal}
  <div class="modal-backdrop" onclick={(e) => { if (e.target === e.currentTarget) showAboutModal = false; }} onkeydown={(e) => { if (e.key === "Escape") showAboutModal = false; }} role="dialog" aria-modal="true" tabindex="-1">
    <div class="modal-box w-full max-w-sm">
      <div class="px-5 py-4 border-b border-overlay/[0.06] flex items-center justify-between">
        <div class="flex items-center gap-3">
          <img src="/logo.png" alt="Clipora" class="w-9 h-9 rounded-xl" />
          <div><h3 class="text-[14px] font-semibold text-fg/80">Clipora</h3><p class="text-[11px] text-fg/30">Clipboard Manager</p></div>
        </div>
        <button onclick={() => (showAboutModal = false)} class="text-fg/25 hover:text-fg/70 transition-colors" aria-label="Close"><svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg></button>
      </div>
      <div class="p-5 space-y-4">
        <div class="text-center">
          <div class="text-[28px] font-bold text-fg/70 tracking-tight">v{appVersion}</div>
          <p class="text-[11px] text-fg/30 mt-1">Everything you copy, beautifully organized.</p>
        </div>
        <div class="p-3 bg-overlay/[0.03] rounded-xl border border-overlay/[0.05]">
          <div class="text-[9px] font-semibold uppercase tracking-[0.1em] text-fg/20 mb-1.5">Maintainer</div>
          <div class="text-[13px] font-medium text-fg/60">Lemayian-dev</div>
        </div>
        <a href="https://isaaclemayian.com" target="_blank" rel="noopener noreferrer"
          class="flex items-center justify-between p-3 bg-overlay/[0.03] hover:bg-overlay/[0.05] rounded-xl border border-overlay/[0.05] transition-colors group">
          <div class="flex items-center gap-2.5">
            <svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="text-fg/60 shrink-0"><circle cx="12" cy="12" r="10"/><line x1="2" y1="12" x2="22" y2="12"/><path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z"/></svg>
            <div><div class="text-[12px] font-medium text-fg/55">Website</div><div class="text-[10px] text-fg/25">isaaclemayian.com</div></div>
          </div>
          <svg xmlns="http://www.w3.org/2000/svg" width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="text-fg/20 group-hover:text-fg/40 transition-colors"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>
        </a>
        <a href="https://github.com/Lemayian-dev/clipora" target="_blank" rel="noopener noreferrer"
          class="flex items-center justify-between p-3 bg-overlay/[0.03] hover:bg-overlay/[0.05] rounded-xl border border-overlay/[0.05] transition-colors group">
          <div class="flex items-center gap-2.5">
            <svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="currentColor" class="text-fg/60 shrink-0"><path d="M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12"/></svg>
            <div><div class="text-[12px] font-medium text-fg/55">GitHub</div><div class="text-[10px] text-fg/25">@Lemayian-dev/clipora</div></div>
          </div>
          <svg xmlns="http://www.w3.org/2000/svg" width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" class="text-fg/20 group-hover:text-fg/40 transition-colors"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>
        </a>
        <div class="p-3 bg-[#FF8A3D]/[0.05] rounded-xl border border-[#FF8A3D]/[0.09]">
          <div class="text-[9px] font-semibold uppercase tracking-[0.1em] text-[#FF8A3D]/40 mb-1.5">Privacy First</div>
          <p class="text-[11px] text-fg/35">All data stored locally. No cloud, no tracking.</p>
        </div>
        <p class="text-center text-[10px] text-fg/15">© 2026 Lemayian-dev · Originally created by Abhijith P Subash · Free and open source under the MIT License</p>
      </div>
      <div class="px-5 py-3 border-t border-overlay/[0.05] flex justify-end">
        <button onclick={() => (showAboutModal = false)} class="btn-primary">Close</button>
      </div>
    </div>
  </div>
{/if}


<!-- Copy as… (paste-as transforms) -->
{#if copyAsTarget}
  <div class="modal-backdrop" onclick={(e) => { if (e.target === e.currentTarget) copyAsTarget = null; }} onkeydown={(e) => { if (e.key === "Escape") copyAsTarget = null; }} role="dialog" aria-modal="true" tabindex="-1">
    <div class="modal-box w-full max-w-xs">
      <div class="px-5 py-4 border-b border-overlay/[0.06] flex items-center justify-between">
        <div><h3 class="modal-title mb-0">Copy as…</h3><p class="text-[11px] text-fg/30 mt-0.5">Transform, then copy to clipboard</p></div>
        <button onclick={() => (copyAsTarget = null)} class="text-fg/25 hover:text-fg/70 transition-colors" aria-label="Close"><svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg></button>
      </div>
      <div class="p-3 grid grid-cols-2 gap-1.5">
        {#each TRANSFORM_OPTIONS as t}
          <button onclick={() => copyAsTarget && copyAsItem(copyAsTarget, t.value, t.label)}
            class="px-3 py-2 rounded-lg text-[12px] text-fg/70 bg-overlay/[0.04] hover:bg-overlay/[0.08] hover:text-fg/90 border border-overlay/[0.06] transition-colors text-left">{t.label}</button>
        {/each}
      </div>
    </div>
  </div>
{/if}

<!-- Snippets manager -->
<!-- Fill snippet inputs -->
{#if useSnippetTarget}
  <div class="modal-backdrop" onclick={(e) => { if (e.target === e.currentTarget) useSnippetTarget = null; }} onkeydown={(e) => { if (e.key === "Escape") useSnippetTarget = null; }} role="dialog" aria-modal="true" tabindex="-1">
    <div class="modal-box w-full max-w-sm">
      <div class="px-5 py-4 border-b border-overlay/[0.06] flex items-center justify-between">
        <div><h3 class="modal-title mb-0">Fill in “{useSnippetTarget.name}”</h3><p class="text-[11px] text-fg/30 mt-0.5">Values for this snippet</p></div>
        <button onclick={() => (useSnippetTarget = null)} class="text-fg/25 hover:text-fg/70 transition-colors" aria-label="Close"><svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg></button>
      </div>
      <div class="p-5 space-y-3">
        {#each snippetInputs as field, i}
          <div>
            <label for={"snipin-" + i} class="modal-field-label">{field.label}</label>
            <input id={"snipin-" + i} type="text" bind:value={snippetInputs[i].value} class="modal-input w-full"
              onkeydown={(e) => { if (e.key === 'Enter') { e.preventDefault(); confirmSnippetInputs(); } }} />
          </div>
        {/each}
      </div>
      <div class="px-5 py-3 border-t border-overlay/[0.05] flex justify-end">
        <button onclick={confirmSnippetInputs} class="btn-primary">Copy</button>
      </div>
    </div>
  </div>
{/if}

<!-- Add Item -->
{#if showAddItemModal}
  <div class="modal-backdrop" onclick={(e) => { if (e.target === e.currentTarget) showAddItemModal = false; }} onkeydown={(e) => { if (e.key === "Escape") showAddItemModal = false; }} role="dialog" aria-modal="true" tabindex="-1">
    <div class="modal-box w-full max-w-md">
      <div class="px-5 py-4 border-b border-overlay/[0.06] flex items-center justify-between">
        <div><h3 class="modal-title mb-0">Add Item</h3><p class="text-[11px] text-fg/30 mt-0.5">Manually add text to your library</p></div>
        <button onclick={() => (showAddItemModal = false)} class="text-fg/25 hover:text-fg/70 transition-colors" aria-label="Close"><svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg></button>
      </div>
      <div class="p-5 space-y-3.5">
        <div>
          <label for="item-content" class="modal-field-label">Content <span class="text-[#FF8A3D]">*</span></label>
          <textarea id="item-content" bind:value={newItemContent} placeholder="Paste or type content here…" rows="5"
            class="modal-input w-full resize-none"
            onkeydown={(e) => { if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) addManualItem(); }}></textarea>
        </div>
        <div>
          <div class="flex items-center justify-between mb-1">
            <label for="item-desc" class="modal-field-label mb-0">Description <span class="normal-case tracking-normal font-normal text-fg/20">(optional)</span></label>
            <span class="text-[9px] tabular-nums {newItemDescription.length > 70 ? 'text-[#FF8A3D]/70' : 'text-fg/20'}">{newItemDescription.length}/80</span>
          </div>
          <input id="item-desc" type="text" bind:value={newItemDescription} placeholder="Short label, e.g. AWS prod key…" class="modal-input w-full" maxlength="80" />
        </div>
        <div>
          <label for="item-group" class="modal-field-label">Group <span class="normal-case tracking-normal font-normal text-fg/20">(optional)</span></label>
          <input id="item-group" type="text" bind:value={newItemGroupInput} placeholder="Group name or leave empty" list="groups-datalist" class="modal-input w-full"
            onkeydown={(e) => { if (e.key === "Enter") addManualItem(); }} />
          <datalist id="groups-datalist">{#each groups as g}<option value={g}></option>{/each}</datalist>
        </div>
      </div>
      <div class="px-5 pb-5 flex items-center justify-between">
        <span class="text-[10px] text-fg/20">{modKey}+↵ to save</span>
        <div class="flex gap-2">
          <button onclick={() => (showAddItemModal = false)} class="btn-ghost">Cancel</button>
          <button onclick={addManualItem} disabled={!newItemContent.trim()} class="btn-primary disabled:opacity-35 disabled:cursor-not-allowed">Add Item</button>
        </div>
      </div>
    </div>
  </div>
{/if}

<!-- Edit Item -->
{#if showEditModal && editingItem}
  <div class="modal-backdrop"
    onclick={(e) => { if (e.target === e.currentTarget) showEditModal = false; }}
    onkeydown={(e) => { if (e.key === "Escape") showEditModal = false; }}
    role="dialog" aria-modal="true" tabindex="-1">
    <div class="modal-box w-full max-w-md">
      <div class="px-5 py-4 border-b border-overlay/[0.06] flex items-center justify-between">
        <div>
          <h3 class="modal-title mb-0">Edit Item</h3>
          <p class="text-[11px] text-fg/30 mt-0.5">Changes apply immediately on save</p>
        </div>
        <button onclick={() => (showEditModal = false)} class="text-fg/25 hover:text-fg/70 transition-colors" aria-label="Close">
          <svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>
        </button>
      </div>
      <div class="p-5 space-y-3.5">
        <!-- Content — primary field, large -->
        <div>
          <label for="edit-content" class="modal-field-label">Content <span class="text-[#FF8A3D]">*</span></label>
          <textarea id="edit-content" bind:value={editContent} placeholder="Content…" rows="6"
            class="modal-input w-full resize-none"
            onkeydown={(e) => { if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) saveEditItem(); }}></textarea>
        </div>
        <!-- Description — secondary field, small cap -->
        <div>
          <div class="flex items-center justify-between mb-1">
            <label for="edit-desc" class="modal-field-label mb-0">Description <span class="normal-case tracking-normal font-normal text-fg/20">(optional)</span></label>
            <span class="text-[9px] tabular-nums {editDescription.length > 70 ? 'text-[#FF8A3D]/70' : 'text-fg/20'}">{editDescription.length}/80</span>
          </div>
          <input id="edit-desc" type="text" bind:value={editDescription} placeholder="Short label, e.g. AWS prod key…"
            class="modal-input w-full" maxlength="80"
            onkeydown={(e) => { if (e.key === "Enter") saveEditItem(); }} />
        </div>
      </div>
      <div class="px-5 pb-5 flex items-center justify-between">
        <span class="text-[10px] text-fg/20">{modKey}+↵ to save</span>
        <div class="flex gap-2">
          <button onclick={() => (showEditModal = false)} class="btn-ghost">Cancel</button>
          <button onclick={saveEditItem} disabled={!editContent.trim()} class="btn-primary disabled:opacity-35 disabled:cursor-not-allowed">Save</button>
        </div>
      </div>
    </div>
  </div>
{/if}

<!-- Confirm -->
{#if confirmModal}
  <div class="modal-backdrop" onclick={(e) => { if (e.target === e.currentTarget) confirmModal = null; }} onkeydown={(e) => { if (e.key === "Escape") confirmModal = null; }} role="dialog" aria-modal="true" tabindex="-1">
    <div class="modal-box w-full max-w-xs">
      <p class="text-[13px] text-fg/55 leading-relaxed mb-5">{confirmModal.message}</p>
      <div class="flex justify-end gap-2">
        <button onclick={() => (confirmModal = null)} class="btn-ghost">Cancel</button>
        <button onclick={() => { const cb = confirmModal?.onConfirm; confirmModal = null; cb?.(); }} class="btn-primary">Confirm</button>
      </div>
    </div>
  </div>
{/if}

<!-- Import Group Name -->
{#if showImportGroupModal}
  <div class="modal-backdrop" role="dialog" aria-modal="true" tabindex="-1">
    <div class="modal-box w-full max-w-xs">
      <h3 class="modal-title">Name imported group</h3>
      <input type="text" bind:value={importGroupNameInput} placeholder="Group name…" class="modal-input w-full mb-3"
        onkeydown={(e) => { if (e.key === "Enter") confirmImportGroup(); if (e.key === "Escape") showImportGroupModal = false; }} />
      <div class="flex justify-end gap-2">
        <button onclick={() => (showImportGroupModal = false)} class="btn-ghost">Cancel</button>
        <button onclick={confirmImportGroup} disabled={!importGroupNameInput.trim()}
          class="h-8 px-4 bg-[#AEB291]/80 hover:bg-[#AEB291] text-black rounded-lg text-[12px] font-semibold transition-colors disabled:opacity-35">Import</button>
      </div>
    </div>
  </div>
{/if}

<!-- ══════════════════════════════════════════════
     TOASTS (unified)
══════════════════════════════════════════════ -->
<Toaster />

<style>
  :global(body) { margin: 0; overflow: hidden; background: transparent; }
</style>
