# koreader-user-patches

## How to use these patches
- Create the `patches` folder in the `koreader` directory if it doesn't exist.
- Place the related `.lua` file in the `patches` folder in the `koreader` directory.
- Follow other steps (like editing the lua file) if mentioned below.
- Restart KOReader.

## 2-sort-tools-menu-alphabetically.lua
Alphabetizes plugin entries that land in a submenu via `sorting_hint` (e.g. Tools > More tools) instead of leaving them ordered by internal plugin id, which rarely matches the displayed label (e.g. `SSH`, `2048`, or any custom plugin not explicitly placed in `reader_menu_order.lua` / `filemanager_menu_order.lua`).

**How it works:**
- Overrides `MenuSorter:sort()` — a copy of KOReader's own implementation (`frontend/ui/menusorter.lua`), changed only in how "orphaned" items (attached via `sorting_hint` rather than an explicit `order` table entry) are appended: they're grouped by `sorting_hint` and sorted with KOReader's own natural-sort comparator (`sort.natsort_cmp()`) on their displayed text, instead of `FFIUtil.orderedPairs`' by-id ordering.
- Explicitly-ordered core menu entries (e.g. Read timer, Calibre, Statistics under Tools) keep their curated position — only the unordered/plugin-added entries get alphabetized.
- Like KOReader since October 2026, an entry whose `sorting_hint` target doesn't exist on this device (e.g. `physical_buttons_setup` on a reader without page-turn buttons, such as a Kobo Aura) is skipped instead of breaking the sort. If the patched sort fails for any other reason, KOReader's own order is used, so the menu is always built.

**Requirements:**
- None. Useful as soon as you have more than a couple of plugins registering menu entries via `sorting_hint` (e.g. several game plugins under Tools).

## 2-release-memory-on-close.lua
Gives memory back once a document is closed, so a large PDF (or DjVu, CBZ…) no longer keeps KOReader's memory high in the file browser — and the "High memory usage… Restart KOReader?" alert stops firing after you've closed the book.

**How it works:**
- KOReader's global document cache (`frontend/document/doccache.lua`) keeps rendered pages in RAM after the book is closed. It is sized at startup to 40% of the free RAM (up to 512 MB) and only trimmed when less than 20% of the RAM is free.
- The patch wraps `ReaderUI:onClose()`: once KOReader has saved the last displayed page to the disk cache and closed the document, it empties the in-memory cache, runs a full garbage collection and calls glibc's `malloc_trim(0)` so the freed memory goes back to the system (skipped where unavailable, e.g. Android).
- Reopening a book stays fast: the page you were on is still restored from the disk cache.

**Cache cap:** `MAX_CACHE_MB` at the top of the file also caps the cache while reading. It defaults to `64` (about 80 pages of a 6" screen, suits 256–512 MB devices such as the Kobo Aura); set it to `nil` to keep KOReader's own size.

**Requirements:**
- None. If you use the memory alert (Device status alerts > High memory usage > Threshold), note its default of 100 MB, which is low for PDFs; 300–400 MB is more realistic.

## 2-dashboard-menu-tab.lua
Adds a Dashboard button (house icon) as the first, leftmost icon of the top menu, in the file browser and while reading. Tapping it closes the menu and opens the [dashboard](https://github.com/t2ym5u/dashboard.koplugin) plugin.

**How it works:**
- Wraps `FileManagerMenu:setUpdateItemTable()` and `ReaderMenu:setUpdateItemTable()` to insert a menu tab with a callback and `remember = false`, the same kind as the reader's "file browser" icon.
- When the menu opens, KOReader re-selects the last used tab, and falls back to the first tab when that one can't be remembered — which would now be the Dashboard button. `TouchMenuBar:switchToTab()` is wrapped so that such an automatic switch lands on the next regular tab instead: only a real tap on the icon opens the dashboard. If that guard can't be installed, the button isn't added at all.
- Change `ICON` at the top of the file to use another icon from `resources/icons/mdlight/` (without `.svg`).

**Requirements:**
- [dashboard.koplugin](https://github.com/t2ym5u/dashboard.koplugin) installed and enabled; without it, nothing is added.
- Remembered tab positions shift by one the first time (the new icon takes the first slot).

## 2-news-downloader-filter.lua
Makes KOReader's News downloader (Tools > News downloader) skip what isn't worth reading on an e-reader: radio and TV replays, videos, weather reports, and the same article listed in several sections of a news site.

**How it works:**
- Uses `userpatch.registerPatchPluginFunc("newsdownloader", …)` to wrap the plugin's `processFeed()`: before anything is downloaded, items whose link matches `SKIP_LINKS` (e.g. `/replay-radio/`, `/video/`) or whose title matches `SKIP_TITLES` (e.g. `^VIDEO`, `Météo`) are removed from the feed.
- Wraps `downloadFeed()` and `createFromDescription()` to remember the links and titles downloaded during the current sync; a later feed listing the same article skips it. The memory is reset at the start of each sync.
- Skipped items don't count towards a feed's `limit`: with `limit = 3` you still get 3 articles that pass the filters.
- Some feeds (franceinfo) reach the plugin with accented letters as stray Latin-1 bytes; titles are re-encoded to UTF-8 before matching, so `Météo` matches them too.
- If filtering fails for any reason, the feed is processed unfiltered: the sync never breaks.
- **Purge:** at the start of each sync, articles older than `KEEP_DAYS` (5 by default) are deleted, judged by the publication date at the start of their file name (`26-12-16_07-46_…`), or by the file's date when there is none. Their reading data (`.sdr`), history and collection entries go with them, as when the file browser deletes a book. Only article files (`.epub`, `.html`, `.htm`, `.pdf`) in the feed folders are touched, never `feed_config.lua`; a feed folder left empty is removed.

**Settings:** edit `SKIP_LINKS` and `SKIP_TITLES` at the top of the file (Lua patterns: escape `-` as `%-`), and `KEEP_DAYS` (`nil` keeps every article).

**Requirements:**
- None. Each skipped item is logged (`news-downloader-filter: skipping …`) in `crash.log` if you want to check what was left out.

## 2-news-folder-newest-first.lua
Lists the News downloader's articles newest first in its feed folders, and only there: the rest of the file browser keeps your own sort order.

**How it works:**
- The News downloader names each article after its publication date (`26-12-16_07-46_Title.epub`), so sorting by name lists the oldest first, and sorting by date follows the download order (a sync fetches the newest article first).
- The patch wraps `FileChooser:genItemTable()`: in a direct sub-folder of the News downloader's folder (its *Change download folder* setting, `<data dir>/news/` by default), files are sorted by name, reversed, whatever the file browser's sort settings say. Anywhere else nothing changes.
- If sorting fails for any reason, the folder is listed in the usual order.

**Requirements:**
- None. Pairs well with `2-news-downloader-filter.lua`.

---

## Credits
`2-sort-tools-menu-alphabetically.lua` is based on KOReader's own `frontend/ui/menusorter.lua` (GPL-3.0).

Repo layout and README convention based on [omer-faruq/koreader-user-patches](https://github.com/omer-faruq/koreader-user-patches).
