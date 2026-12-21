<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/readme-header-dark@2x.png">
    <img alt="Sukusho" src="docs/brand/readme-header-light@2x.png" width="640" height="160">
  </picture>
</h1>

<p align="center">
  Screenshots and screen recordings for your Mac, with markup, share links, file sharing and file requests from your own Cloudflare account.
</p>

<p align="center">
  No account, no Sukusho server: uploads, comments and likes stay in your Cloudflare account.
</p>

<p align="center">
  <a href="https://github.com/tommyent/sukusho/releases/latest"><strong>Download</strong></a> ·
  <a href="https://tommyent.github.io/sukusho/"><strong>Website</strong></a> ·
  <a href="docs/features.md"><strong>All features</strong></a> ·
  <a href="docs/"><strong>Docs</strong></a>
</p>

<a href="docs/screenshots/share-page.jpg"><img src="docs/screenshots/share-page.jpg" alt="A Sukusho share page in a browser" width="100%"></a>

## Features

Click a picture to see it full size.

<table>
  <tr>
    <td width="33%" valign="top"><a href="docs/screenshots/scrolling-capture-strip.jpg"><img src="docs/screenshots/thumbs/scrolling-capture-strip.jpg" alt="One tall travel page capture with the visible section boxed, beside the browser window" width="100%"></a><br><b>Scrolling Capture</b> of a whole page</td>
    <td width="33%" valign="top"><a href="docs/screenshots/editor.jpg"><img src="docs/screenshots/thumbs/editor.jpg" alt="A marked-up travel page in the image editor" width="100%"></a><br><b>Image editor</b> with labels, arrows and blur</td>
    <td width="33%" valign="top"><a href="docs/screenshots/studio.jpg"><img src="docs/screenshots/thumbs/studio.jpg" alt="A travel site recording in Studio" width="100%"></a><br><b>Screen recording</b> and Studio</td>
  </tr>
  <tr>
    <td valign="top"><a href="docs/screenshots/share-options.jpg"><img src="docs/screenshots/thumbs/share-options.jpg" alt="Share Options" width="100%"></a><br><b>Share links</b> with expiry, password and end-to-end encryption</td>
    <td valign="top"><a href="docs/screenshots/gallery.jpg"><img src="docs/screenshots/thumbs/gallery.jpg" alt="A gallery page" width="100%"></a><br><b>Galleries</b>: up to 100 screenshots behind one link</td>
    <td valign="top"><a href="docs/screenshots/comments.jpg"><img src="docs/screenshots/thumbs/comments.jpg" alt="Comments on shared captures" width="100%"></a><br><b>Comments and likes</b> come back to the Library</td>
  </tr>
  <tr>
    <td valign="top"><a href="docs/screenshots/library.jpg"><img src="docs/screenshots/thumbs/library.jpg" alt="The Library capture grid and search" width="100%"></a><br><b>Library</b> with search inside captures</td>
    <td valign="top"><a href="docs/screenshots/send-to-rex.jpg"><img src="docs/screenshots/thumbs/send-to-rex.jpg" alt="Send to Rex open over a marked-up page: a list of coding agents and a message" width="100%"></a><br><b>Send to Rex</b>: a screenshot and a message into a coding agent’s prompt, on this Mac or another; a busy agent’s send waits its turn</td>
    <td valign="top"><a href="docs/screenshots/agent-prompt.jpg"><img src="docs/screenshots/thumbs/agent-prompt.jpg" alt="Four bug report frames with a red pen loop and ringed pointer" width="100%"></a><br><b>Bug reports</b> for people and coding agents, and <b>how-to guides</b></td>
  </tr>
  <tr>
    <td valign="top"><b>Pipelines &amp; Drop Zone.</b> Chain resize, optimize, WebP/JPEG, OCR and share steps in Library → Pipelines, then drop files on the menu bar icon or shake Drop Grid.</td>
    <td valign="top"><b>Themes &amp; Glass.</b> Pick Classic, Chip or Glass separately for App Windows and Editors in Settings → Appearance, over Solid, <a href="docs/screenshots/library-background.jpg">Wallpaper</a> or Transparent blur.</td>
    <td valign="top"><b>Command Palette (⇧⌘P).</b> Run any window’s commands, jump to pages or Settings, search captures and clips, and try on themes live.</td>
  </tr>
  <tr>
    <td valign="top"><b>Multi-track Studio.</b> Layer text, image and video overlays, edit audio lanes with Detach Audio, shuttle with J/K/L, and place numbered bug-report markers (⌃⇧M).</td>
    <td valign="top"><b>Clipboard, Apps &amp; windows.</b> Draggable ⌃⌘V clipboard popup with an opt-in launcher (apps, snippets, <code>z</code> folders, calculator), snippets that expand as you type, and window management (⌃⌥⌘M fills the screen, then centers the window at 80%).</td>
    <td valign="top"><b>Optimize, Measure &amp; drag.</b> Shrink PNGs and JPEGs, measure pixel distances with a loupe, and drag captures out of the Library.</td>
  </tr>
  <tr>
    <td valign="top"><b>Capture Text (⇧⌘O).</b> Drag around text, a table or a QR code anywhere on screen, and what it says is on your clipboard.</td>
    <td valign="top"><b>Apps &amp; Agents.</b> Let Claude Code, Codex and other MCP clients capture, find and share through Sukusho, with your OK in its own window.</td>
    <td valign="top"><b>Saved &amp; Undo.</b> Star a capture or clip to keep it at hand, and bring captures back from the Trash with ⌘Z, names, tags and links included.</td>
  </tr>
  <tr>
    <td valign="top"><b>Drop or paste into the Library.</b> Drop images on Screenshots, movies on Recordings, or both on All Captures. You can also press ⌘V. Sukusho edits a local copy. Use the Files page to upload for sharing.</td>
    <td valign="top"><b>One file or several.</b> One image opens in the annotation editor. One movie opens in Studio. Import a batch to stay in the Library and choose what to edit next.</td>
    <td valign="top"><b>Edit from Clipboard.</b> With clipboard history on, copy an image file or its pathname in Finder to see a thumbnail. Choose Edit to open a copy. The first saved edit adds it to the Library.</td>
  </tr>
</table>

[All features →](docs/features.md)

## Install

1. [Download Sukusho](https://github.com/tommyent/sukusho/releases/latest) and open the DMG.
2. Drag Sukusho to Applications and open it.
3. Allow Screen & System Audio Recording when macOS asks.

Sharing is optional: it runs on a Worker in your own Cloudflare account ([set it up](docs/sharing-setup.md)). Everything else works without it.

[![Deploy to Cloudflare](https://deploy.workers.cloudflare.com/button)](https://deploy.workers.cloudflare.com/?url=https://github.com/tommyent/sukusho-worker)

macOS 26.0 or later. Signed, notarized, and checks for updates itself.

## Docs

[Features](docs/features.md) · [Privacy and permissions](docs/privacy.md) · [Sharing setup](docs/sharing-setup.md) · [Build from source](docs/building.md) · [Release notes](docs/releases/)

## Credits and licence

Sukusho began as a fork of [Screendrop](https://github.com/fayazara/Screendrop) by Fayaz Ahmed and is now a separate project, not affiliated with or supported by Screendrop. Please report Sukusho problems in [Issues](https://github.com/tommyent/sukusho/issues).

Screendrop's code is available under [CC0 1.0 Universal](LICENSE-CC0); this fork's own changes are under the [MIT License](LICENSE). See [NOTICE](NOTICE) for details and third-party licences.
