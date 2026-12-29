# Notifications that look like aVi

Status: approved 2026-12-28.

**Why.** Notifications were sent with `osascript`, so macOS showed them with a
generic script icon, and clicking one had nothing to do with avi.

**What.** They come from a small `aVi.app`: the logo on a dark tile, the title
"aVi", the same messages and the same `notify` and `sound` settings. Clicking
one brings the terminal to the front.

- avi makes the app in its state directory the first time, with tools that come
  with macOS, and again when its script or icon changes. It has no Dock icon.
- macOS asks once whether to allow notifications from aVi.
- If the app cannot be made or opened, the plain notification is sent instead.
- macOS refuses notifications from an app under `/tmp`.
- macOS puts an icon that is not a tile on a pale tile of its own, hence the
  dark one in `assets/notifier-icon.svg`; the `.icns` is made from it.

Not included: the banner's shape, colours and font, which macOS draws, and
jumping to the session that was clicked.

## Approaches

1. An AppleScript app made on the spot. *Chosen.* Nothing to install.
2. A compiled Swift app. Allows buttons such as Approve, but needs Apple's
   developer tools on every machine.
3. A banner avi draws itself. Full control of the look, but no Notification
   Center or Focus unless rebuilt.
