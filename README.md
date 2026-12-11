# Get Link

A World of Warcraft: Forever addon for finding any item in the game database and
dropping a real, clickable item link into any chat channel.

This repository is a fork of the original **GetLink** addon by
[vxjt](https://www.curseforge.com/members/vxjt/projects) / Magoo#11812. All
credit for the original concept and code goes to them — this fork is a ground-up
rework of the engine and GUI to make the addon work on the WoW Forever client.

## Why a rewrite?

The original was written for retail WoW. The Forever client differs in ways that
break it:

- The global `GetItemInfo` no longer exists — items are queried through
  `C_Item.GetItemInfo`.
- `CopyToClipboard` is protected (addons may not call it), and markup pasted
  from the clipboard arrives as inert text, never a clickable link.
- `SendChatMessage` links from addons are silently stripped by the server.
- Scanning the item table the old way (thousands of async lookups per second)
  jams the client's item-load queue and hangs the game at ~92%.

## How it works

**One-time background build.** On first run the addon scans the entire item ID
range and builds a searchable index of every item's name and rarity colour. The
scan is split into a cheap synchronous existence check
(`C_Item.GetItemInfoInstant`) plus a small, time-budgeted queue of async name
loads, so it never freezes the game — you can keep playing while it runs (a few
minutes). Progress shows as `Building... N%`.

**Compact storage.** The finished index is stored in SavedVariables (`GLData`)
as one compact string, not a 30k-row table, so it serialises in milliseconds
and a mid-build reload simply resumes where it left off.

**Real clickable links.** When you pick a result, the link is inserted into the
chat input box — exactly as if you shift-clicked the item in your bags — and the
box is focused, so one press of Enter sends it. Links are rebuilt from the
client's own item-link payload; hand-built `|Hitem:id|h` links are rejected by
the server, which is why the addon captures the real payload during the build.

**GUI.** `/glgui` opens a search window: type to filter, results are colour-coded
by item rarity. Click a result to insert its link and close the window;
shift-click to insert and keep it open for grabbing several items. Alt-drag
anywhere on the window to reposition it (position is remembered).

## Commands

| Command | Description |
| --- | --- |
| `/gl <text>` or `/getlink <text>` | Search the database from the chat line; results print as clickable links (up to 30). |
| `/glgui` | Open or close the search window (up to 50 results). |
| `/gldev status` | Show build state: version, item count, link-payload count, scan position, queue depth. |
| `/gldev purge` | Wipe the index and rebuild it now. |
| `/gldev chatbox` | Diagnostics: show which chat input box the addon resolved (useful if links fail to insert). |

## Routing a link to a channel or whisper

Type the chat command first, then click a result — the link is inserted after
whatever you already typed:

- `/g ` then click → link to guild
- `/p Name ` then click → link to a party member
- `/w Name ` then click → whisper

## Installing

Unzip `GetLink` into your addon folder:

```
World of Warcraft\_forever_\Interface\AddOns\GetLink
```

`/reload` (or restart the client), wait for *"Get Link: The database has been
updated"*, then search with `/gl` or `/glgui`.

## Version

Current version: **9.0** (Forever port). The version number matches the
addon's internal database version; bumping it forces every user's index to
rebuild once.

## License / credit

Original addon: GetLink by vxjt / Magoo#11812.
Forever port: deekjx.
