# Merum: new functions and better old ones, 2026-12-22

No complaints of other people were gathered for merum: everything here rests on the code of main (`4c6b974`), the
decisions written down for the app, and judgement. «How often» is therefore a guess from how the app is used, not a
count. Best first. The bounds: the fewest controls and settings, the same behaviour every time, the system's own look
and words, nothing about the person sent anywhere.

Four are working drafts, each alone on its branch from `4c6b974`. Their shared logic was compiled and tested on Linux;
the AppKit, SwiftUI and UIKit files were checked for syntax only, so a first build may show a compile error. Each commit
message says how to try its function by hand.

To try one on a Mac, give the test copy a folder of its own, so it runs on notes made for the trial:

```sh
git switch draft/found-line && ./test && TEST=1 ./build && mkdir -p ~/Desktop/merum-try
open "Merum Test.app" --args --data ~/Desktop/merum-try
```

## Drafted

**1. The line that was found** · `draft/found-line` · Mac, iPhone, iPad
- What: while a search is typed, a found row shows the text around the first match, not the note's beginning; on the
  iPhone and iPad the note then opens at that place, as it does on the Mac.
- Whom, how often: everybody who searches, at every search. Notes begin alike («Note Three»), and the row now shows
  why it is in the list.
- Cost: about 50 lines and a small shared file; nothing new on screen.
- Could go wrong: while the found note is typed in, its row keeps the line as the search found it. On the iPhone a note
  opened from a search no longer opens at its end; the caret stands after the match so dictation replaces nothing.

**2. New Merum Note Containing Selection** · `draft/service-new-note` · Mac
- What: text selected in any app goes into a new note from the Services menu, or by a key set in System Settings, with
  Merum in front.
- Whom, how often: whoever collects texts, several times a day: one step for ⌘C, ⌥⌘M, ⌘N, ⌘V, and the clipboard keeps
  what it held. It is «pressed, pasted, went on» without the pasting.
- Cost: about 30 lines; nothing in Merum itself, one line in other apps' Services menus (macOS can switch it off).
- Could go wrong: macOS may list a new service only after a while or a new login; apps that draw their own text without
  the system's menus offer no Services.

**3. Counts of the selection** · `draft/count-selection` · Mac, iPhone, iPad
- What: with text selected, the counts line says «Selected: 24 characters · 4 words · ≈ 7 tokens».
- Whom, how often: whoever cuts prompts, posts or forms to a length; daily for some, never for others, who see no change.
- Cost: about 60 lines; no control, the line that is there already.
- Could go wrong: on a narrow iPhone the longer line shortens its numbers sooner («12K chars»).

**4. Every word, any order, any keyboard** · `draft/search-words` · Mac, iPhone, iPad, merum-cli
- What: «friday lisbon» finds «Lisbon on Friday», and when nothing is found «ghbdtn» is read as «привет».
- Whom, how often: everybody with more than a screen of notes, weekly; the keyboard part everybody who types in two
  alphabets, whenever the wrong layout is on.
- Cost: one shared file of 130 lines in place of the rule written three times; nothing on screen.
- Could go wrong: two common words find more notes than the exact phrase did. The keyboard part knows English, Russian and
  Ukrainian only; it is tried only when nothing is found as typed, so it never mixes into other results.

Drafts 1 and 4 change the same lines of the search; the others merge with only neighbouring additions in tests and
AGENTS.md. To take both, take 4 first and let 1 ask `Search.place` for the place in `Found`'s stead.

## Next, not drafted

**5. Return in the search opens the first found note.**
- What: type, Return, and the note is open with the keys in it; ↓ goes into the list instead.
- Whom, how often: everybody on a keyboard, at every search; today the way from the field to a note is the mouse or ⌘L.
- Cost: 15 lines on the Mac, a few on the iPad. Could go wrong: Return before the search is done must wait for it.

**6. `merum-cli replace NOTE OLD NEW`.**
- What: changes one passage and refuses when OLD is missing or stands twice, as models' own editing tools do.
- Whom, how often: whoever lets a model keep a note; at every edit. Today it must write the whole note again, slow for a
  long one and over whatever was typed meanwhile.
- Cost: 40 lines in cli.swift, three in the skill. Could go wrong: little; one undo step like `write`.

**7. New Note with Selection (⌃⌘N).**
- What: a passage selected in a note moves into a note of its own; the Finder has the same key for a folder.
- Whom, how often: whoever dictates or pastes first and sorts later; weekly. Cost: 25 lines, one menu item nobody sees.
- Could go wrong: move or copy? Move, with one ⌘Z for both notes, which the undo must be taught to do in one step.

**8. Text dropped on the list becomes a note.**
- What: a selection, a file or a picture dragged onto the notes list makes a new note there, by the same rules as a paste.
- Whom, how often: mouse people on the Mac and iPad, now and then. Cost: 40 lines beside the list's own reordering.
- Could go wrong: a drop between rows in a sorted list lands elsewhere than the line showed; so drop on the whole list.

**9. Merum in the iPhone's share sheet.**
- What: text shared from any app becomes a new note, the iPhone's form of draft 2.
- Whom, how often: whoever reads on the phone; weekly. Cost: high: a second target with its own signing, a shared
  container and a hand-over to the app, for the app alone syncs.
- The widgets and controls went because «Open App» does the same faster; this one brings a text along, which it can't.

**10. Move the line up or down (⌥⌘[ and ⌥⌘], Xcode's keys).**
- What: the caret's line, or the lines selected, trade places with the next one; one undo step for a run of presses.
- Whom, how often: whoever keeps lists and prompts in plain text; daily for some. Cost: 60 lines, all testable, two items
  in the unseen Edit menu. Could go wrong: the last line has no line break of its own.

**11. Back to the note before (⌃⇥).**
- What: goes between the last two notes, as ⌘⇥ does between two apps.
- Whom, how often: whoever takes from one note into another; the ⌘1…⌘9 keys change places when the list sorts by date.
- Cost: 15 lines. Could go wrong: an empty note left goes away, so «the one before» is then the one before that.

**12. Combine Notes.**
- What: several notes picked in the list become one, in the list's order, joined as Copy joins them.
- Whom, how often: whoever dictates in pieces; monthly. Cost: 30 lines, one item in the list's right-click while several
  are picked. Could go wrong: it removes notes, so it must be one undo step, and it lengthens a menu kept short.

**13. Save all picked notes.**
- What: ⌘S with several notes picked saves each as its own file into the Save To folder.
- Whom, how often: a backup or a move, a few times a year. Cost: 20 lines; merum-cli does it already in a loop.

**14. The text as it was before today.**
- What: a note's text from the last day it was opened, for a passage overwritten and noticed only after a restart.
- Whom, how often: rarely, but then nothing else helps. «Deleted is deleted, ⌘Z brings it back» stands for deleting, an act
  one sees; a stray key or a model's `write` over a selection is not seen, and undo ends when the app quits.
- Cost: high: a second copy of every changed text, a place to ask for it, and the question what iCloud keeps. Last for
  that reason; `merum-cli cat NOTE --before` could be all of its interface.

## Looked at and left out

- Return continuing a typed «- » or «1. »: a mark nobody typed appears by itself, against «nothing appears by itself».
- Clickable links, formatting, checklists, arithmetic, themes, timers, auto-delete, widgets, a menu bar icon, a customisable
  toolbar: decided against before, and nothing here answers the reasons.
- Names from the first line: the names were chosen on purpose, and the found line and the preview do their work.
- A second window or two notes side by side: the app is one window that a key brings and sends away.
- Folders and tags: pinning, the sorts and a search by words carry the number of notes the app is for.
