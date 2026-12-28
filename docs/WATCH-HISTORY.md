# Move watch history between devices

This guide covers the Beta 4 preview. The history file contains the titles, dates and progress for one profile. You can use it without a Trakt or Simkl account.

## Find Watch history

| Device | Where to look |
| --- | --- |
| iPhone, iPad or Mac | Open Settings → Backup & Restore → Watch History. |
| Android phone or tablet | Open Settings → Library → Watch history. |
| Android TV | Search Settings for Watch history. If the TV has no compatible file picker, use a phone or tablet with the same profile and enable profile sync to transfer changes. |
| Apple TV | Use your iPhone, iPad or Mac with the same profile. Enable profile sync if you want changes to reach the TV. |
| Web | Open Settings → Watch history. Imports stay in that browser profile. |

## Export, review and import

1. Select the non-Kids profile whose history you want to move. Choose **Export JSON** for a transfer or **Export CSV** to review the records in a spreadsheet.
2. Save the file somewhere private. Anyone who can open it can read your viewing history. Keep an original copy before editing it.
3. Open the destination profile. On iPhone, iPad or Mac, go to **Import** and select **Choose CSV or JSON**. On Android, select **Import watch history**. On the web, select **Import history**. Choose the file and review the proposed changes. Cancel if the profile or counts look wrong.
4. Confirm the import. VortX keeps newer progress when records overlap. A file only changes the movies and episodes it contains.

On the native apps, profile sync can carry imported progress to other devices. A synced account may need a connection to check available space. On the web, **Remember future completions on this device** is optional. Export your browser history before signing out, which clears the local copy. A browser import leaves account history and Continue Watching unchanged.

## Import a downloaded Trakt history file

Choose **Import Trakt history** and select a UTF-8 JSON file up to 16 MiB or 50,000 events, whichever limit comes first. VortX reads the file on your device without signing in to Trakt. Review the eligible movies and episodes, completed plays, duplicates, unavailable records and existing progress. Cancel to leave history unchanged.

The Trakt history reader supports a JSON array of individual completed plays. Each event needs a UTC `watched_at` date ending in `Z` and a `type` of `movie` or `episode`. A movie needs `movie.title` and `movie.ids.imdb`. An episode needs `show.title`, `show.ids.imdb`, `episode.season` and `episode.number`. Season zero is valid for specials. The reader skips entries without an exact match. It never guesses based on a title.

The reader counts each distinct event `id` once. When an ID is absent, a movie or episode can contribute at most one play per UTC second unless distinct IDs establish additional plays. Each movie or episode keeps its latest date and the count from the file. Importing the same file again leaves existing progress unchanged. Use one complete history file when moving repeat plays. Separate partial exports do not add their counts together.

Use the history array on its own. An account backup, a list of watched shows, extra fields, conflicting IDs, credentials or links can prevent the entire file from being imported. The browser keeps imports on this device. To see a native import on another device, the source profile must upload changes and the destination must sync that same profile.

## Prepare a file

Use UTF-8 and keep the file within 16 MiB and 50,000 rows. If another service uses different columns, map them to the fields below before importing. A title alone is ambiguous. Use the IDs from the same catalogue as the destination profile.

Here is a movie watched to the end and an episode paused fifteen minutes in. Both examples contain the same two records.

```csv
type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched
movie,tt0000101,tt0000101,"Rain, Again",2026-02-10T19:30:00Z,true,0,5100000,1
series,tt0000212,tt0000212:1:2,North Pier,2026-02-11T20:15:00Z,false,900000,2700000,0
```

```json
{
  "format": "vortx.watch-history",
  "version": 1,
  "entries": [
    {
      "type": "movie",
      "metaId": "tt0000101",
      "videoId": "tt0000101",
      "title": "Rain, Again",
      "watchedAt": "2026-02-10T19:30:00Z",
      "watched": true,
      "offsetMs": 0,
      "durationMs": 5100000,
      "timesWatched": 1
    },
    {
      "type": "series",
      "metaId": "tt0000212",
      "videoId": "tt0000212:1:2",
      "title": "North Pier",
      "watchedAt": "2026-02-11T20:15:00Z",
      "watched": false,
      "offsetMs": 900000,
      "durationMs": 2700000,
      "timesWatched": 0
    }
  ]
}
```

Use your own catalogue IDs in place of the illustrative IDs above. Keep every CSV column in the order shown. Use `movie` or `series`, and write `true` and `false` in lower case. A movie uses the same ID twice. For a series, put the series ID in `metaId`. For an individual episode, use `metaId:episode` or `metaId:season:episode` in `videoId`. Both suffixes must be numbers. For example, `tt0000212:1:2` identifies season 1, episode 2. Preserve the exact numbering used by your catalogue, including specials.

Write dates in UTC with a trailing `Z`. Positions and durations use whole milliseconds. For an unfinished episode, set `watched` to `false` and give a positive position. Set the duration to zero if you don't know it. With a known duration, the position must stay within it.

Some CSV titles begin with an extra apostrophe to keep a spreadsheet from interpreting them as formulas. Leave that apostrophe in place when transferring the file. If a spreadsheet changes the IDs or the dates, go back to the original export or use JSON.
