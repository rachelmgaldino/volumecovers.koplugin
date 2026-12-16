# volumecovers.koplugin

A [KOReader](https://github.com/koreader/koreader) plugin for [rakuyomi](https://github.com/yuuki-kagura/rakuyomi) manga readers: when the device sleeps or locks on a manga chapter, the sleep screen shows the cover of the volume that chapter belongs to, instead of the chapter's first page.

Rakuyomi downloads each chapter as its own CBZ file, so to KOReader every chapter is a separate "book" whose cover is its first page: usually a credits page, a chapter title card or a random panel. Collected volumes (tankōbon) have real cover art; this plugin finds which volume a chapter is in and shows that cover.

## How it works

- **Which volume a chapter is in** comes from the series' English Wikipedia article, which lists each volume with its chapter numbers (the `{{Graphic novel list}}` template). The plugin tries "List of *Series* chapters" first, then searches Wikipedia and follows the article's link to its own volume list. When an article lists volumes but not their chapters, the chapter map comes from MangaDex instead, capped at the latest volume Wikipedia lists.
- **The covers** come from MangaDex's volume covers, English edition first, then Japanese, then any.
- **Chapters not in a volume yet** (the newest ones, still only in the magazine) show the latest released volume's cover. When MangaDex has no cover for a chapter's volume yet, the chapter shows the closest earlier volume's cover, and MangaDex is asked again at most once a week. When MangaDex later prefers another edition of a cover (an English one added), or rakuyomi's series cover link changes, the new cover replaces the old. A chapter with no number, or a series with no match, shows the series cover from rakuyomi; if there's none, the first page as before.
- **Covers follow your downloads.** When rakuyomi downloads a chapter, the plugin downloads the cover that chapter needs. When chapters are deleted with rakuyomi's Cleaner or a chapter's Remove, covers no remaining chapter uses are deleted too; chapters deleted any other way are caught at the next download, deletion or KOReader start. Rakuyomi's "Chapter storage path" setting is followed. Downloads happen in a background process and only when Wi-Fi is already on; the plugin never turns Wi-Fi on itself.
- **Careful with deleting and with the network.** Covers are only deleted when the plugin knows which chapters exist: if rakuyomi's database is locked or unreadable, or rakuyomi's chapters folder is missing or unreadable (storage not mounted, a wrong path), the sync changes nothing and waits for the next one. A series with no title in rakuyomi's database isn't looked up online (only its rakuyomi series cover is downloaded). A request that fails (no answer, a page that isn't JSON) is retried an hour later instead of being saved as "no match"; a download that isn't an image (a bot-check page) is thrown away. A background fetch is stopped after 10 minutes; the series it finished before that are kept. A time saved in the future (a wrong clock, later corrected) doesn't hold a series back.
- **Never a pre-release cover.** A volume that Wikipedia lists with a release date after today counts as not out yet: its chapters show the latest released volume's cover. The date read is the original (Japanese) one, or the English one when the volume has no original-date field at all; an original date that is empty or unreadable ("?", "TBA") counts as unknown, and a volume with an unknown date counts as released. A date without a day counts as the month's last day, and one without a month as December 31, so a volume due "June 2027" isn't taken as out on June 1. When a field holds more than one date, the first one counts; footnotes are ignored.
- **The sleep screen only reads.** It shows the cover the last sync saved for the chapter; a chapter the sync hasn't seen yet (the few seconds after a download or an open) keeps its first page.
- **Only the sleep screen changes.** The file browser's thumbnails and book info keep the real first page.

Works with KOReader's own sleep screen ("Book cover" mode) and with the [Customisable Sleep Screen](https://github.com/pxlflux/customisablesleepscreen.koplugin) plugin, including its lock screen.

## Installation

Copy the whole `volumecovers.koplugin` folder into your KOReader `plugins/` directory:

```
koreader/plugins/volumecovers.koplugin/
```

Restart KOReader. **Volume covers** shows up at the top level of the **Tools** menu. Rakuyomi must be installed and enabled.

## Menu

- **Show volume covers on sleep screen**: on by default.
- **Refresh now**: re-checks every series (Wi-Fi must be on). Normally not needed: series are re-checked on their own when a downloaded chapter is past the known volumes and the last check is over a week old.
- **Series**: one entry per series, showing which Wikipedia page and MangaDex title it matched and which covers are saved (volume numbers and the series cover). When a match is wrong, **Fix Wikipedia match** and **Fix MangaDex match** search and let you pick the right one; your pick is kept. After a Wikipedia fix, chapters keep their covers until the picked page is read. After a MangaDex fix, the old match's volume covers are deleted by the sync a few seconds later (they belong to the wrong series); chapters show the series cover, or their first page, until the new covers download. Series with no chapter downloaded any more stay in the list, so a new download doesn't have to match again. While covers are being downloaded in the background, the Fix actions and Delete all covers ask you to try again in a minute.
- **Delete all covers**: frees the space (each cover is about 1 to 5 MB). Matches are kept; covers for chapters still downloaded come back at the next sync.

## Files it writes

- `koreader/cache/volumecovers/<series>/`: the covers, as downloaded (`vol_<n>_<MangaDex file name>.jpg`/`.png`, `series_<hash of the link>.jpg`).
- `koreader/settings/volumecovers.lua`: the on/off setting, each series' matches and chapter map, and which cover each downloaded chapter shows.

It reads rakuyomi's `database.db` read-only, for chapter numbers and series titles, the identity rakuyomi stores in each CBZ's zip comment, and one key of rakuyomi's `settings.json` (`storage_path`, where chapters are saved).

## Known limitations

- Wikipedia coverage decides which series work: a series without an English Wikipedia volume list (or a MangaDex chapter map) shows the series cover.
- Chapter numbering must match between rakuyomi's source and Wikipedia. Sources that renumber chapters (or count extras as chapters) can land a chapter one volume off near volume boundaries.
- A series' volume list is only re-checked (at most weekly) when a downloaded chapter is past the known volumes, so a newly released volume's cover appears once you download a chapter past the previous last volume. A volume whose cover MangaDex doesn't have yet is asked for again at most weekly, so its cover can show up to a week after MangaDex adds it (or at once with **Refresh now**).
- Release dates are read from the forms the volume lists use ("June 4, 2021", "4 June 2021", "2021-06-04", "June 2021", "2021", `{{Start date|2021|6|4}}`); a volume whose date can't be read counts as released.
- Only chapters saved in rakuyomi's chapters folder get volume covers: with rakuyomi's "Write chapters to RAM (protect eMMC)" on, chapters keep their first page.
- Chapters deleted other than by Cleaner or Remove (Remove from library, "Delete downloads after marking as read", rakuyomi's storage size limit) trigger nothing; their covers are deleted at the next sync (the next download, deletion or KOReader start).
- It hooks rakuyomi internals (listed below), each on its own, so a rakuyomi update that renames one turns off only that trigger; KOReader's log names any it couldn't find. The sleep screen swap keeps working as long as `extensions/CbzDocument.getCoverPageImage` exists.

## Rakuyomi functions it hooks

| Function | Why |
|---|---|
| `extensions/CbzDocument.getCoverPageImage` | the cover swap (sleep screen callers only) |
| `ChapterListing:downloadChapter` (its callback) | a chapter was downloaded or opened |
| `ChapterListing:prunePreloadJobs` | preloaded chapters finished downloading |
| `ChapterListing:updateChapterList` | bulk download jobs finished |
| `ChapterListing:revokeChapter` | a chapter's Remove |
| `LoadingDialog:showAndRun` | only while Remove runs: the sync waits for its subprocess |
| `Backend.removeFile` | Cleaner deleted chapter files |

Not a rakuyomi hook: the plugin's own `onReaderReady` asks for a sync when the reader opens a rakuyomi chapter, so one opened from History or the file browser (which skips rakuyomi's code) is covered too.

### Why Remove is hooked on `ChapterListing` and not on `Backend`

Rakuyomi runs a chapter's Remove through `LoadingDialog:showAndRun`, which runs the `Backend` call in a subprocess (`Trapper:dismissableRunInSubprocess`). A hook on the `Backend` function fires in that subprocess, and a sync asked for there is lost when it exits. So the plugin wraps the `ChapterListing` method that starts the dialog: while the method runs, its dialog is marked, and when that dialog returns in KOReader's own process (the subprocess is done, the file is gone), a sync is asked for.

## Structure

```
volumecovers.koplugin/
├── _meta.lua
├── main.lua                 -- installs the hooks, adds the menu, first sync
├── lib/
│   ├── vc_hooks.lua         -- cover swap and sync triggers on rakuyomi
│   ├── vc_sleepcaller.lua   -- "is the sleep screen asking?" (call stack check)
│   ├── vc_sync.lua          -- scan chapters, keep/delete covers, background fetch
│   ├── vc_store.lua         -- paths and saved state
│   ├── vc_menu.lua          -- the Tools menu
│   ├── vc_wikipedia.lua     -- find the series' volume list on Wikipedia
│   ├── vc_wikitext.lua      -- parse volume lists out of wikitext
│   ├── vc_mangadex.lua      -- MangaDex search, covers, chapter map
│   ├── vc_volmap.lua        -- chapter -> volume, and which cover to show
│   ├── vc_zip.lua           -- read rakuyomi's ids from a CBZ's zip comment
│   ├── vc_net.lua           -- HTTP with timeouts
│   └── vc_num.lua           -- numbers from outside: finite only
└── tests/
    ├── run.lua              -- unit tests on saved Wikipedia/MangaDex responses
    ├── sync_local.lua       -- sync and cover swap against a rakuyomi folder
    └── fixtures/
```

### Why a call-stack check instead of hooking the sleep screen

Customisable Sleep Screen replaces KOReader's `Screensaver.show` and does not call the previous version for its own screens, so a hook around `Screensaver.show` only works if it loads in the right order, and its lock screen can redraw on its own, outside `Screensaver.show`. Instead, the plugin overrides the cover function of rakuyomi's document class and, when called, walks the Lua call stack (`debug.getinfo`) to see whether the sleep screen code is the caller. That works whatever order plugins load in and covers every path that draws a sleep or lock screen, while thumbnails never see the swap.

## Tests

With KOReader's LuaJIT (a desktop KOReader install, e.g. `/usr/lib/koreader` on Linux), no emulator:

```
cd volumecovers.koplugin
/usr/lib/koreader/luajit tests/run.lua /usr/lib/koreader
```

`tests/sync_local.lua` runs headless against KOReader's own libraries and a rakuyomi folder; its header gives the arguments.
