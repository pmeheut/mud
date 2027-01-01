HUMANS Guide to Mud
===============================================================================

Welcome! This is Mud.

Mud does just one thing — it marks up Markdown! — and it does it really well.

> Tip: You can find this manual in the **Help** menu.


## Document directory

### Orientation

- [README](../README.md)
- [AGENTS](AGENTS.md)


### Guides

- [Change tracking](Guides/change-tracking.md)
- [Plan-based workflows with Claude Code](Guides/plan-workflows.md)
- [Markdown primer for coding agents](Guides/primer.md)
- [Command-line usage](Guides/command-line.md)
- [Setting preferences from the command line](Guides/preferences.md)
- [Sandbox limitations](Guides/sandbox-limitations.md)
- [Comments specification](Guides/spec-comments.md)


### Examples

- [Feature showcase](Examples/feature-showcase.md)
- [Alerts & asides](Examples/alerts-and-asides.md)
- [Emoji shortcodes](Examples/emoji-shortcodes.md)
- [Mermaid diagrams](Examples/mermaid-diagrams.md)
- [Math expressions](Examples/math-expressions.md)
- [Code highlighting](Examples/code-highlighting.md)
- [Image embedding](Examples/image-embedding.md)
- [Link handling](Examples/link-handling.md)
- [Tables](Examples/tables.md)
- [Footnotes](Examples/footnotes.md)
- [Front matter](Examples/front-matter.md)
- [Markdown parsing stress test](Examples/markdown-parsing.md)


## Keyboard shortcuts

### Files

| Shortcut | Action                          |
| -------- | ------------------------------- |
| ⌘N       | Create a document and edit it   |
| ⌘O       | Open a document or a folder     |
| ⇧⌘O      | Open a document on another machine |


### Documents on another machine

**File > Open Remote…** opens a file over SSH and saves it back there. Type
`host:path` (`mac.local:~/notes.md`), or paste an absolute path to look for it
on the last host used. Tab completes names, and Return opens. Hosts, keys, and
settings come from your `~/.ssh` folder; a password is asked for when needed.

Mud edits a copy kept on this Mac. Each save and each comment is sent at once,
and changes made on the other machine show up within a few seconds. When it
can't be reached, or when both sides changed, a bar over the document says so
and nothing is overwritten until you choose. The other machine needs only an
SSH server: on a Mac, turn on **Remote Login** in System Settings > General >
Sharing.

A file can also be opened from a link, with neither SSH nor a VPN, through a
small server of your own. `Relay/README.md` in the source says how to set it up.


### Viewing

| Shortcut  | Action                                |
| --------- | ------------------------------------- |
| Space     | Toggle Mark Up / Mark Down mode       |
| ⌃⌘S or F3 | Show / hide sidebar                   |
| ⌃⌘C       | Show / hide changes                   |
| ⌃⌘R       | Toggle readable column                |
| ⌃⌘H       | Fold every heading                    |
| ⇧⌘H       | Unfold every heading                  |
| F6 or ⌘L  | Cycle lighting (Auto → Bright → Dark) |

Fold and unfold appear in the View menu only while **Foldable headings** is on
in Settings > Up Mode, and only in Mark Up mode.


### Comments

| Shortcut | Action                             |
| -------- | ---------------------------------- |
| ⌘⇧K      | Add a comment on the selected text |
| C        | Same, or the block being pointed at |
| ⌃⌘K      | Show / hide the Comments column    |


### Zoom

| Shortcut | Action      |
| -------- | ----------- |
| ⌘+       | Zoom in     |
| ⌘-       | Zoom out    |
| ⌘0       | Actual size |


### Find

| Shortcut     | Action         |
| ------------ | -------------- |
| ⌘F, F4, or / | Open Find bar  |
| ⌘G           | Find next      |
| ⌘⇧G          | Find previous  |
| Escape       | Close Find bar |


### File

| Shortcut | Action                                       |
| -------- | -------------------------------------------- |
| ⌘O       | Open…                                        |
| ⌘W       | Close window                                 |
| ⌘R       | Reload                                       |
| ⌘P       | Print…                                       |
| ⌘⇧E      | Open In — your editor                        |
| ⌘⇧B      | Open In Browser _(direct distribution only)_ |
