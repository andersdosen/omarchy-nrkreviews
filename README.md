# NRK Anmeldelser (NRK Reviews)

Browse [NRK's reviews](https://www.nrk.no/anmeldelser) — film, series, TV,
music, performing arts, books, games, art, architecture, and comedy — from
the [Omarchy](https://omarchy.org/) bar, with the same category filter as
the site itself.

[![NRK Anmeldelser for Omarchy — browsing NRK's reviews from the bar, filtered by category](preview.png)](preview.png)

| Action | Effect |
|---|---|
| Left click / <kbd>Enter</kbd> | Open the review on nrk.no (or activate "Load more") |
| Right click / <kbd>Space</kbd> | Copy the review's URL to the clipboard (or activate "Load more") |
| <kbd>↑</kbd> / <kbd>↓</kbd> or <kbd>k</kbd> / <kbd>j</kbd> | Navigate reviews and the "Load more" button |
| Category dropdown | Filter to one of NRK's review categories |
| Minimum-score slider / <kbd>1</kbd>–<kbd>6</kbd> / <kbd>←</kbd> <kbd>→</kbd> (<kbd>h</kbd> <kbd>l</kbd>) | Hide reviews below the picked score |
| "Load more" | Fetch the next page of reviews |
| ↻ (top right) / <kbd>r</kbd> | Refresh the current list |
| ↗ (top right) | Open nrk.no/anmeldelser directly in your browser |
| ⚙ (top right) | Swap the list for the settings view |
| <kbd>Tab</kbd> / <kbd>Shift</kbd>+<kbd>Tab</kbd> | Switch to the next / previous bar panel |
| <kbd>Esc</kbd> | Close the panel |

The settings view holds a language override, background-refresh interval,
notification toggle and category filter, background thumbnail prefetching,
and a link to this plugin's GitHub page.

## Install

Requires Omarchy 4 or later (the plugin system this relies on isn't
available in earlier versions).

```bash
omarchy plugin add https://github.com/andersdosen/omarchy-nrkreviews.git --enable
```

You'll be prompted to pick a bar section (left/center/right) for the icon.

## How it works

Reviews come from NRK's own `autonomous-content/plugs.json` endpoint —
the same one that backs "load more" and the category filter on
nrk.no/anmeldelser. It's unofficial, so NRK could change or remove it
without notice.

The category dropdown mirrors NRK's own grouping (e.g. "Film & series"
covers both film and series, "Performing arts" covers musicals, opera,
theatre, and dance). The minimum-score slider is local-only — NRK's API
doesn't support score filtering server-side — so it filters whatever
page(s) you've already loaded, and hides itself under "Top lists" and
"Architecture" since those are mostly unscored content.

## Language

By default ("System" in the settings view), the UI follows Omarchy's
selected language live (via `Commons.Translations`), falling back to the
base language (e.g. `es-ES` → `es`) and then English (`en`). Shipped
catalogs live under [`i18n/`](i18n/) for Norwegian (`no`), English (`en`),
Swedish (`sv`), German (`de`), Danish (`da`), Finnish (`fi`), Spanish
(`es`), and Italian (`it`). To add a language, add a matching
`i18n/<code>.json` catalog with the same keys as [`i18n/en.json`](i18n/en.json)
and register its native name in [`Catalog.qml`](Catalog.qml) so it shows
up in the picker. Pull requests adding new languages are welcome.

The settings view's "Language" dropdown overrides system-language
detection with a specific choice instead — Norwegian first, then
English, then the rest alphabetically by each language's own native
name. It takes effect immediately and persists across restarts.

## Theming

Colors, fonts, and spacing all follow your active Omarchy theme — the
panel reads the same bar foreground color, accent, and font as the rest
of the shell, so it re-themes automatically when you switch themes, no
restart needed. Same panel, three themes:

<table>
<tr>
<td align="center"><a href="docs/preview-gruvbox.png"><img src="docs/preview-gruvbox.png" alt="Gruvbox theme" width="260"></a><br>Gruvbox</td>
<td align="center"><a href="docs/preview-lupine.png"><img src="docs/preview-lupine.png" alt="Lupine theme" width="260"></a><br>Lupine</td>
<td align="center"><a href="docs/preview-ethereal.png"><img src="docs/preview-ethereal.png" alt="Ethereal theme" width="260"></a><br>Ethereal</td>
</tr>
</table>

## New-review indicator

A background check (on by default, every 20 minutes — configurable in
settings) marks the bar icon with a small dot when a new review is
published, and sends a desktop notification naming it unless you've
turned that off. You can optionally restrict the badge and notifications
to specific review categories in settings. Clicking a single-review
notification opens the review; opening the panel clears the dot.

## Data & privacy

- Review listings come from `www.nrk.no/komponenter/api/autonomous-content/plugs.json`,
  fetched both when you open the panel and by the periodic background check.
- Thumbnails load from NRK's own image CDN (`bilder.nrk.no`), resized to a
  small size, and are cached to disk under
  `$XDG_CACHE_HOME/omarchy-nrkreviews/thumbs/` (`~/.cache/...` if unset)
  so browsing the same list twice doesn't re-fetch them. Old thumbnails
  are pruned automatically (older than 30 days or beyond the 200 most
  recent files). When background refresh is enabled, thumbnails for newly
  polled reviews are prefetched by default (configurable in settings).
- Opening a review uses your default browser (`omarchy-launch-browser`);
  copying a link uses `wl-copy`; new-review notifications use
  `omarchy-notification-send`.

## Disclaimer

This is an independent, unofficial client for NRK's public review
listings and is not affiliated with, endorsed by, or sponsored by NRK
(Norsk rikskringkasting) in any way. All review content, images, titles,
and the NRK name and logo belong to NRK — this plugin only displays
publicly available data from nrk.no and claims no ownership over any of
it.

## Uninstall

```bash
omarchy plugin remove andersdosen.nrkreviews
```

## License

MIT — see [LICENSE](LICENSE). The MIT license covers this plugin's own
code only, not NRK's content, trademarks, or branding (see Disclaimer
above).
