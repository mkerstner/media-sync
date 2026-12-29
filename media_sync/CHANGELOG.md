# Changelog

## 2.10.0

- **A plain list of the files each run processed**, at the end of its log: when,
  whether it was uploaded, downloaded, deleted or failed, and the full path.
  Files that answers from the review were carried out for are listed too.
- **All of them are kept** in `/config/media_sync/history.tsv`, for as long as
  the log (`log_keep_days`). The integration shows the latest 50 from 1.14.0.
- **The log is shorter at the default level.** The blocks with `Transferred`,
  `Checks` and `Elapsed time` are only there from `files` up. During a long
  transfer over WebDAV there is a line on how far it is every five minutes.
- **Fixed: a kept file that could not be copied left the review** as if it had
  been. The file itself stayed where it was. It now stays in the review, and
  the run is reported as failed.

## 2.9.3

- **The firewall rule in the README and documentation was incomplete.** It let
  rclone's folder listings through, but not the request that corrects the date
  of a file, so such a file failed with `403 Forbidden` on every run. If you use
  the rule, replace its first line with the new one.
- **A date that cannot be set no longer fails the run** over WebDAV. That is
  only tried when the content is the same on both sides, so nothing is missing.
  The log names the files and the reason, and the folder pair is skipped again
  while nothing changes.
- **The log no longer calls files "(gone)" that are there.** Items waiting for a
  decision, and items tried again, were labelled that way.
- The state file lists what could not be transferred by name, for the summary
  of the integration from 1.13.1.

## 2.9.2

- **Lock files of open documents are no longer synced**: `.~lock.<name>#` from
  LibreOffice and `~$<name>` from Microsoft Office. With new files copied by
  themselves, such a file went to the other side while a document was open, and
  the review asked about it once the document was closed. This holds on
  existing installs too, without adding a pattern. Lock files waiting in the
  review are taken off it by the next sync; those already copied stay where
  they are until you delete them.
- **Runs with changes finish sooner.** Keeping the list of known files up to
  date, new in 2.9.0, was slow for a folder pair with many files, most of all
  on a small machine. In a test with 19,000 files it now takes about a tenth
  of the time.

## 2.9.1

Only the README changes, the sync itself is the same as in 2.9.0.

- **The firewall rule moved to the end of the README**, under a new section
  "Advanced setup". It sat in the middle of the two ways to connect, where
  everyone had to scroll past it. The part on WebDAV now points to it.

## 2.9.0

New files can go to the other side by themselves. Only deletions still ask.

- **New files are told from deleted ones.** Each folder pair now remembers the
  names of the files it has seen on both sides. A file on one side only that
  is not among them was added, one that is was deleted on the other side. The
  list is made by itself from the files on Home Assistant, without a full
  comparison. If it is ever wrong, a question too many is asked or a deleted
  file comes back; nothing is deleted because of it.
- **New setting "New files"**, under Syncing: `copy` puts new files on the
  other side without asking and names them in the log, `ask` has them wait for
  a decision. **An existing install keeps asking** until you set it to `copy`;
  only installs that start with this version copy from the beginning. Files
  already waiting need one last decision. New files on the server then come to
  Home Assistant without asking, so it needs the room for them.
- **One comparison instead of two** over WebDAV. Looking for what is only here
  and what is only there used to list both sides once for each; one pass now
  answers both, so a run with changes lists the server three times rather than
  four.
- **The review says why a file waits** - gone from the other side, or new -
  with the integration from 1.13.0.
- With deletion protection off, a new file on Home Assistant is copied to the
  server instead of being deleted, when New files is set to `copy`.
- Big files that rclone copies in several streams are counted in the summary;
  they were left out of it.

## 2.8.1

- **The change check skips what the sync excludes.** It followed changes into
  folders the pair leaves out - such as a `Media` folder excluded from a pair
  over the whole share, or the `.DAV` folders of the general excludes - asking
  the server about each of them and naming them as compared. Changes there
  change nothing the pair syncs, so they are now neither looked into nor
  recorded nor reported, and a pair whose only change is in an excluded folder
  compares nothing but its top-level files. The patterns are read the way the
  sync reads them: anchored with a leading `/` or matched anywhere, with `*`,
  `**`, `?`, `[...]` and `{a,b}`.
- **Excludes that start with `#` work.** Every line starting with `#` was taken
  for a comment, so Synology's `#recycle/` and `#snapshot/` from the default
  excludes - and any of your own starting with `#` - never reached the sync,
  and those folders were synced. Only a `#` on its own or followed by a space
  is a comment now. If such folders were synced before, they now stay where
  they are on both sides and are no longer kept in step.

## 2.8.0

A change deep inside a big folder no longer compares the whole folder.

- **The change check follows a change down to its folder.** It used to stop
  two levels below the pair, so one changed file deep inside a large folder -
  even a lock file an office program creates and deletes again - compared
  every file of that folder, in both directions. It now follows the changed
  folders down, one request each, and compares only the folder the change is
  in. "How deep to look for changes" is how far it may follow. New installs
  start at 10; an existing install keeps its setting - Home Assistant does
  not change stored settings on an update - so if yours is still at 2, raise
  it to 10 under the app's Advanced settings.
- **A branch with no record yet is learned in one go**, and the log says so
  ("N server folders looked at for the first time"). The next change there is
  narrowed to its own folder.
- **A budget of 1,000 requests per pair and run** keeps the check from ever
  costing more than it saves; whatever it does not reach is compared whole.
- **The log says what a narrowed comparison covers**, by folder name, and
  names a folder the check could not look into, with what the server
  answered. Both used to happen silently.

## 2.7.0

The app's SSH key is easier to find, and SSH has a setup section of its own.

- **The public key is printed on every start** over SSH, not only on the
  start that created it, so it can always be found in the Log tab. Should the
  public half have gone missing, it is made again from the private key.
- **The state file carries the public key** (only the public half, and only
  over SSH), so the integration can show it on the Media Sync device from
  1.12.0.
- **A "Connecting over SSH" section** in the documentation: the three
  settings, where the key comes from and where to find it, how to give it to
  the server, what the server needs, the server's fingerprint, and how to
  replace the key. The setup steps no longer suggest that a key is made on
  every first start - only with SSH selected.
- The settings say plainly that SSH has no password, and why.

## 2.6.1

- **The review can say where a folder is.** The state file now carries, for
  each folder pair, the folder on Home Assistant, the folder on the server as
  Nextcloud's file list shows it (or `user@host:path` over SSH), and for
  Nextcloud the address of its web interface. The integration (from 1.10.1)
  shows both paths at the top of a folder's form and links to the folder in
  Nextcloud.

## 2.6.0

The review can show what is known about each file.

- **Size and modification time** of every waiting file, from the side that
  has it.
- **When it was deleted on the server**, from the Nextcloud trash bin, for
  files that are now only on Home Assistant. Only deletions made through
  Nextcloud are there.
- **Since when it has been on one side only**: between the last time the pair
  was in step and the run that found the difference. Kept for both sides and
  both ways of connecting.
- The details are kept next to the review list, in `pending-info.tsv`, and
  shown by the integration from 1.10.0. The server is asked about a file once,
  when it first turns up, so a review that waits costs nothing extra.

## 2.5.4

- **A ready-made exclusion for a web application firewall.** Behind ModSecurity
  with the OWASP Core Rule Set, rclone's folder listings are refused with a
  bare `403 Forbidden`: they carry an XML body without a `Content-Type`
  header, which rule 920340 does not allow (Core Rule Set 4.30). The README and
  the documentation now give a rule that lifts that one check for rclone's
  listings only, and has their body read as XML so it is still inspected.
  Nothing in the app itself has changed.

## 2.5.3

- **Applying a review says what it came to.** A review that could not be
  carried out - for example because the server would not answer the check
  before deleting - still ended on "Review decisions applied" and counted as
  a success. The run now ends by saying how many items were carried out and
  how many could not be and stay in the review, and a run that left any
  undone is reported as failed, saying how many.
- **The quick change checks label their requests as XML.** They were sent as
  if they were a submitted form, which a web application firewall in front of
  Nextcloud may refuse. A refused check counts as "changed", so behind such a
  firewall every run compared everything.
- The documentation says what to do when a firewall in front of Nextcloud
  refuses rclone's folder listings.

## 2.5.2

A pair the server would not list is no longer taken as having nothing to do.

- **A refused listing makes the pair fail, not the review.** When the server
  refused to list a pair (for example `403 Forbidden`) the empty answer was
  read as "nothing is missing": the review was cleared, and the pair was
  recorded as synced, so later runs skipped it as unchanged. Such a pair is
  now not synced that time. Its waiting items stay in the review and stay
  held, nothing is copied either way, nothing is recorded, the next run tries
  again, and the log says what the server answered.
- **Retries are no longer counted as items.** rclone reports each retry of a
  run and each root it could not list at error level. Those were counted as
  items that "could not be transferred", so one refusal read as six failed
  files. Only real items are counted now, each once; a root that could not be
  listed fails the pair instead.
- **Items in a folder that could not be read stay in the review.** They used
  to drop out of it until the folder could be read again.
- **The check before deleting honours the pair's own excludes.** Applying a
  review compared the pair without them.
- **"Nothing is waiting for a decision any more"** is only said after a run
  that went through.
- Over SSH, a scan that could not reach the server is treated the same way.
- Records from 2.5.0 and 2.5.1 are retired, as they could hold a pair as
  synced that was not. The first run compares each pair in full.

## 2.5.1

- **Decisions can name a single file.** A review decision used to name a folder
  and take every candidate inside it. It can now also name one file, so the
  integration's review (from 1.9.0) can let you choose file by file. Folder
  decisions work exactly as before.
- **The Log tab says what is waiting, folder by folder.** Every run now ends
  with the same rows the review shows - pair, folder, how many files, and on
  which side - instead of a count per pair. When the list is the same as after
  the run before, it says so in one line, and when a review has been emptied
  it says that too.
- The integration is now installed from the Home Assistant **Marketplace**,
  which replaced HACS in 2026.11; the documentation says how.

## 2.5.0

Runs over WebDAV compare what changed instead of everything, including while
items are waiting in the review.

- **An open review no longer forces a full comparison.** A pair holding items
  that waited for a decision used to throw away its record of the last sync,
  so every later run compared the whole pair until the review was empty. In
  both directions every new file waits there first, so for a library growing
  on both sides that was nearly every run, around the clock. Waiting items are
  now carried from one run to the next - still in the review, still held - and
  a quiet pair is skipped after one request.
- **One-direction runs keep the other direction's open items.** A pull used to
  copy back files whose deletion on this side the review was asking about, and
  drop the question with them. They now stay where they are and in the review.
- **Changes in the pair folder itself are handled by name.** The names at the
  top are compared with the ones on record, and only what came or went is
  compared, instead of everything.
- **Narrowed runs no longer miss things.** A top-level folder deleted here
  alongside another change, changes inside server folders with umlauts or
  other non-ASCII names, and a server folder removed while another was added
  could all go unnoticed until a full comparison. Folder names with spaces can
  now be followed down the tree. A folder deleted on the server is dropped
  from the record instead of making every later run compare the whole pair.
- **Nothing is recorded as settled before it is.** What the server reported
  is kept back until the pair has synced, the record carries the time the
  pair started, and items that failed to transfer are tried again on the next
  run instead of waiting for something nearby to change.
- **Folder times are left alone.** rclone stamped every folder above a file
  it copied with a new time, so one photo pulled in four levels down made the
  next run compare that whole branch again - and on the server each folder
  touched was a request of its own. A run that copies files now leads the next
  one to look once at the folders that received them, and nothing more.
- **`--full` is a full comparison again**, and starts the records afresh.
- **The log says why** whenever a pair is compared in full, and an unchanged
  list of waiting items is reported in one line instead of in full every run.
- **`deletions.txt` stops growing without bound.** It is appended to only
  when a list changes, and trimmed to its most recent part past 5 MB.
- Past two hundred changed folders the comparison rolls up to their parents
  rather than giving up.

The first run after updating compares every pair in full once, since records
from earlier versions are retired.

## 2.4.0

The state file now carries what a run moved, so an automation can report it.

- **Both transports are counted.** The tally only ever understood rsync, so a
  WebDAV run never reported what it had transferred at all. rclone says the
  same things in words at info level - `Copied (new)`, `Copied (replaced
  existing)`, `Updated modification time`, `Deleted` - and those are read now.
- **The per-file lines are always asked for and no longer always shown.** They
  are what the count is made of, so both transports are told to produce them
  whatever the log setting; below **Files** verbosity they are counted and
  dropped rather than printed. The log reads exactly as it did.
- **`changes` in the state file**, one entry per folder pair and direction,
  carrying new, updated, deleted, timestamp-only, metadata, new folders and
  failed, plus a handful of example paths. Counts are exact; the examples are
  capped, the same compromise the deletion groups make.
- Items that could not be transferred are recorded too, so a summary can say
  what did not go as well as what did.

Read it with the **Get changes summary** action in the integration, from 1.7.0.

## 2.3.7

2.3.5 fixed local deletions going unreported, but did it bluntly: anything
changing on the Home Assistant side meant comparing the whole pair, which on a
large share is the slowest thing the app does.

- **The Home Assistant side is now narrowed too.** One walk of the local folder
  finds everything whose time has moved since the last sync, and the folders
  those sit in are compared. Deleting a file moves the folder holding it,
  deleting a folder moves its parent, and editing a file moves the file -
  taking the folder in each case covers all three.
- **The two answers are added together**, so a run compares what moved on the
  server and what moved here. Neither side can hide a change from the other,
  which was the fault 2.3.5 fixed, and neither drags in the whole pair to do
  it.
- It gives up and compares everything when something was added or removed
  directly in the pair root - a top-level folder that has gone leaves nothing
  to name - or when more than two hundred folders have moved, past which the
  filter costs more than the comparison it saves.
- The log says what it found on each side: `4 folder(s) changed here and 1 on
  the server - comparing only those`.

Needs no new setting. **How deep to look for changes** still applies to the
server side, where each level costs a request; the local walk is free by
comparison and always exact.

## 2.3.6

- Wording only. The full comparison was described as the way to catch changes
  made "without Nextcloud knowing". Nextcloud is one WebDAV server among
  several, and the point holds for any of them: whatever serves the share is
  what keeps the change markers, so anything writing to the storage underneath
  it leaves those markers untouched. Said that way instead.

## 2.3.5

Files deleted on the Home Assistant side went unreported again, this time for
a different reason than in 2.3.0.

- **The change check no longer narrows a run when this side has changed.** The
  descent added in 2.2.0 follows folders whose tag moved *on the server*, and a
  deletion here moves nothing there. The scan reads the same filter, so the one
  folder that had changed was excluded from it and the deletions were never
  looked for. When this side has moved, the pair is compared in full - which is
  what happened before 2.2.0 anyway. Narrowing still applies to the common
  case, where only the server has changed.
- **A find that fails is no longer read as "nothing has changed".** The local
  check hid its own errors and an empty answer meant "all quiet", so any
  failure looked exactly like a folder in which nothing had happened. Anything
  it cannot establish now counts as changed, which is the rule everywhere else
  in the app.
- **-quit is no longer assumed.** Not every find has it, and one that does not
  prints an error and stops - which the point above then read as "all quiet".
  Which form to use is settled once, at startup.
- The skip line now says what it checked, so a wrong answer can be seen rather
  than guessed at.
- Stamps written by an earlier version are retired: one of them may say a pair
  is settled when a deletion on this side was never looked for. The first run
  after this update compares everything.

## 2.3.4

Fixes a line 2.3.2 introduced:

```
[Documents pull] could not compare Work/Server/Server-Notes.md: sizes differ
```

Comparing is exactly what had happened. The file is on both sides at different
sizes, which is neither a failure nor any business of a scan looking for items
that exist on one side only - both copies exist, so neither is a candidate for
deletion, and the sync that follows settles which one wins.

- **Every difference is now recognised as an answer rather than a problem.** In
  the underlying tool a file on one side only, two files of different sizes and
  two files whose hashes disagree are all reported at error level, because that
  is how it says "these two are not identical". 2.3.2 named only the first of
  those, so the rest were announced as failures to compare.
- A genuine per-item problem still reaches the log, in plain words, along with
  any folder that could not be read.

## 2.3.3

A WebDAV run against a deep folder tree kept ending on:

```
http2: server sent GOAWAY and closed the connection; LastStreamID=6623,
ErrCode=unknown error code 0xfffffc7a, debug="The user callback function failed"
```

- **New Advanced setting: Use HTTP/1.1 for WebDAV**, on by default. Over HTTP/2
  every request is a stream on one connection, and a server limits how many
  streams one connection may carry. Listing a deep tree runs to thousands of
  requests, so the limit is reached partway through and the server closes the
  connection, taking every request still in flight with it. HTTP/1.1 spreads
  the same work over a pool of connections and recycles them as it goes.
- **Lowering Parallel WebDAV requests does not help with this**, which is worth
  knowing because it is the obvious thing to reach for. That limit counts
  requests over the life of one connection, not how many run at once, so
  halving the parallelism halves nothing.
- `0xfffffc7a` is -902, nghttp2's "callback failure", so this is the Apache in
  front of Nextcloud giving up on the connection rather than the app giving up
  on a request. Turn the setting off if your server handles HTTP/2 well.

Nothing was ever deleted because of it: a folder whose listing failed is
already reported as unreadable, and everything inside it is held back from the
review until it can be read.

## 2.3.2

A WebDAV scan used to end on a line that read as a failure:

```
NOTICE: Failed to check with 3 errors: last error was: 3 differences found
```

Nothing had failed. In the underlying tool's vocabulary a file on one side and
not the other counts as an *error* - that is how it signals "these two are not
identical" - so on a first run that number reaches the thousands, and every one
of them is the answer the scan was asked for.

- **What reaches the log is now decided by what is allowed through, rather than
  by naming the noise.** The old list had to be extended every time the tool
  found a new way to say the same thing, and it had leaked three times.
- Progress is stated in the app's own words, with a timestamp and the folder
  pair, like every other line: `compared 5114 items so far`. The percentage is
  gone - the total was only ever "as many as reached so far", so it read 100%
  from the first line onwards.
- Three things are never filtered: a folder that could not be read, an item
  that could not be compared, and anything meaning the answer cannot be trusted
  at all - a wrong address, a refused password, a server that did not answer.
  Those are rewritten into plain words rather than dropped.
- `--verbose` hands over the tool's own output untouched, for when what it said
  matters more than how it reads.

Only the WebDAV scan was ever noisy; the rsync one never printed this at all.

## 2.3.1

Applying a review of several hundred deletions took about an hour.

- **The list is now removed in one operation instead of one per file.** Each
  item had its own rclone or ssh invocation, which paid for process start,
  connection and authentication before it could send a single request - around
  five seconds each, whatever the server did. 695 items took an hour that the
  same server clears in a couple of minutes.
- The log says how many are going and names the first ten, rather than printing
  a line per file.
- If the removal reports errors, nothing from that batch is recorded as done,
  so those items stay in the review and can be tried again. Anything that did
  go is dropped from the list by the re-check on the next run, so retrying
  costs nothing.

## 2.3.0

Deleting files on the Home Assistant side was never reported, and in "both"
mode the deletion was undone before anything looked for it.

- **Every scan now runs before any transfer.** A run used to scan and sync one
  direction, then scan and sync the other. In "both" mode the pull therefore
  copied back whatever had just been deleted locally, and the push that
  followed found nothing missing and said nothing. Deletions on the *server*
  side were reported - the pull scans first - and then quietly put back by the
  push.
- **Items waiting for a decision are held out of the transfer.** The log has
  always said they were "left alone"; now they are. Without this, confirming
  "delete it on the server" would remove a file the same run had just restored
  locally, and it would come straight back as a candidate in the opposite
  direction.
- **A pair with an unanswered review is never skipped.** The quick check asks
  whether either side has changed since the last sync. Both sides can be
  perfectly quiet while a review is still outstanding, and a skipped pair
  reports nothing - so the notification was cleared by the next run and the
  candidates were lost.
- **Stamps written by an earlier version are retired.** One of them may say a
  pair is settled when a local deletion was silently reversed instead, so the
  first run after this update compares everything. That run will take as long
  as a full one.

## 2.2.0

- New Advanced setting **How deep to look for changes**, default 2. Until now,
  anything changing anywhere meant comparing the whole pair. The check now
  follows the change down the tree and compares only the folders that actually
  moved - so editing one file under one folder no longer means walking all the
  others.
- 0 keeps the old all-or-nothing behaviour. 1 narrows to the top-level folder,
  2 to the one below it, up to 10.
- Anything it cannot work out falls back to comparing that branch in full: a
  folder whose name cannot be decoded safely, a folder that has disappeared, an
  answer that did not look as expected. Being wrong costs a wider comparison,
  never a missed change.

## 2.1.0

- New `--full` option, which compares everything even where the server says
  nothing has changed. The quick check takes the server at its word, which is
  right except when the storage behind a WebDAV share is written to directly:
  Nextcloud does not always know, and will go on saying nothing has changed.
- Documented the two schedules worth running together - a check every few
  minutes, which is now cheap enough to be sensible, and a full comparison
  once a day to catch what the quick one cannot see.
- Fixed the link to the settings on the Info tab, which pointed at a file
  rather than the Documentation tab and so went nowhere.

## 2.0.2

- Brought the documentation on scan progress up to date. It described an error
  count climbing into the thousands and explained why not to worry about it -
  but that line has been filtered out of the log since 1.9.4, so it described
  something no longer visible. It now describes the line that is: the check
  count, and what its two numbers mean.

## 2.0.1

- A skipped folder pair now says when it last synced:
  `nothing has changed on either side since the last sync at 2026-09-04 16:12
  - skipped`. The time was already there, being the age of the record the
  check reads; it just was not shown, which left no way to tell a pair that
  syncs constantly from one that has quietly not run for a week.

## 2.0.0

**You will need to fill in the connection settings once after updating.** The
old ones cannot be carried over, for the reasons below. Note down your current
values before you update.

- The connection settings are now three sections instead of one list:
  **Connection** (which protocol, and the base folder), **SSH connection**, and
  **WebDAV connection**. Each says whether it applies, so there is no longer a
  screen of eight fields with nothing to say which half to fill in.
- **How to connect** now reads `SSH` and `WebDAV` rather than `ssh` and
  `webdav`. An app can only label a choice by changing the value itself,
  which is part of why the old settings do not carry over.
- The SSH fields moved from `source.remote_host` to `ssh.host`, and likewise
  for the WebDAV ones. Anything set in YAML or an automation needs the new
  names.

## 1.10.0

- New Advanced setting **Skip folders that have not changed**, on by default
  and only used over WebDAV. Nextcloud gives a folder a new tag whenever
  anything inside it is updated, and the change carries up to the parents, so
  one question against the top of a pair answers whether anything below it
  moved. A run with nothing to do now finishes in seconds instead of listing
  every folder to find that out.
- The local side is checked as well, so a change made in Home Assistant is
  still picked up. Deletions count: removing a file moves the time on the
  folder that held it.
- Anything uncertain counts as changed - an unreadable tag, a pair that has
  never synced - so the cost of being wrong is a slow run, never a missed one.

## 1.9.10

- **Confirming a deletion in the review now actually deletes.** Every run
  records its state as "running" before doing anything, and at that moment the
  list of candidates it has found is empty - which was taken to mean nothing
  is pending, and cleared the file holding the previous run findings. A
  `--resolve` run therefore deleted its own input before reading it, reported
  "no recorded candidates left to act on", and discarded the decisions it had
  been started to carry out.
- The file is now only cleared by a run that reached the end and found
  nothing. A run that is still going, or that failed, leaves it alone.

Deletion protection does not need to be turned off to confirm a deletion. It
never did - the review was simply unable to act.

## 1.9.9

- The Info tab now describes both ways to connect. It still said the app works
  with any server reachable over SSH and that there is no password to store,
  which stopped being the whole story when WebDAV arrived in 1.7.0.
- It also says what to check before choosing WebDAV: a Nextcloud folder that
  is external storage is reached better through the storage itself.

## 1.9.8

- Scan progress says something again. 1.9.4 compressed it to one line, but
  the one-line form carries only the transfer counters, which a scan never
  touches - so it reported `0 B / 0 B, -, 0 B/s, ETA -` every thirty seconds
  and nothing else. The line now shown is the check count, which is the one
  that moves: `Checks: 5114 / 5114, 100%, Listed 11963`.
- The rest of the block stays out of the log: nothing is transferred during a
  scan, and its error count is the number of differences found.

## 1.9.7

- Corrected the advice on **Parallel WebDAV requests**. Raising it is right
  when the folders are Nextcloud own storage and wrong when they are external
  storage: each request there opens a connection to whatever is behind it,
  and those are limited, often to around ten. Asking for more
  than the limit makes requests fail for want of a connection, which looks
  like a folder that lists and then cannot be opened.
- 1.8.0 raised the default to 16 and recommended going higher, which is above
  that limit and made matters worse for anyone in that position.

## 1.9.6

- Withdrew the advice to normalise filenames with `convmv`. It rested on a
  diagnosis that does not hold: Nextcloud own clients read those names
  without trouble, so the names were never the problem. Renaming files in
  bulk is a large thing to do on a guess, and this told people to do it.
- A folder that lists and then cannot be opened now points at the external
  storage question instead, which is where that failure actually comes from.

## 1.9.5

- Documented when **not** to use WebDAV. A Nextcloud folder that is external
  storage is a view onto something else - SFTP, SMB, S3 - and syncing it over
  WebDAV routes every listing through Nextcloud into that other system, then
  moves every byte twice. Point the app at the real storage instead. Over SFTP
  that is the SSH transport, and Nextcloud goes on serving the same files
  because it is the same filesystem.

## 1.9.4

- The scan reports progress on one line instead of a five-line block every
  thirty seconds.
- Documented the error count that appears while scanning. The tool underneath
  counts every one-sided file as an error, so the number is the count of items
  found rather than a sign of trouble, and "retrying may help" does not apply
  to it.

## 1.9.3

- Reverted the change in 1.9.2, which was wrong. `file not in <somewhere>`
  is not a failure: rclone logs it for every file that is on one side and not
  the other, which is exactly what the delete scan is looking for. Treating
  those as unreadable folders held back every deletion candidate there was,
  so the review would have shown almost nothing. 1.9.1 already covers the
  real case, where a folder cannot be listed at all.
- Those lines no longer reach the log either. There is one per difference,
  thousands on a first run, and each says what the candidate list already
  says while reading like something went wrong.

## 1.9.2

- Widened the guard added in 1.9.1. It recognised a folder the server could
  not list, but not the other shape the same problem takes: the server names
  an item and then refuses to resolve it, once per item, with `file not in
  webdav root`. Those items were still being offered for deletion.
- The folder holding an unresolvable item is now held back as a whole,
  including items it did not complain about, because a listing that went
  wrong part way cannot be trusted for the rest of it.
- An unresolvable name directly at a pair root no longer holds back the
  entire pair.

## 1.9.1

- A folder that cannot be read is no longer treated as an empty one. Listing
  it fails, everything inside it is reported as missing from the other side,
  and the review then offered those files for deletion - files that are on the
  server the whole time. The folders rclone or rsync could not read are now
  named in the log, and nothing inside them is proposed for deletion until
  they can be read again.
- The re-check that runs before a confirmed deletion applies the same rule, so
  a decision made earlier cannot delete through a folder that has since become
  unreadable.
- Fixed applying review decisions over WebDAV. The remote side was addressed
  as `user@host:` there as well, which is an SSH address, so keeping or
  deleting a reviewed item could not find the server.

## 1.9.0

- A run that fails on individual items now finishes the rest of them. It names
  what it could not handle, carries on to the remaining folder pairs, and
  reports the run as failed at the end. Until now the first unreadable path
  stopped everything, so one file could block a whole library.
- A failure that cannot name any item - a wrong address, a refused login -
  still ends the run immediately, because there is nothing to carry on with.
- The last successful sync is no longer recorded when items failed.

## 1.8.2

- Added `.DAV/` to the default excludes. WebDAV clients leave that folder
  behind as their own bookkeeping, so it exists on one side, never the other,
  and turns up as a deletion candidate for ever.

## 1.8.1

- Excluded folders are now genuinely skipped over WebDAV instead of being
  walked and then discarded. rclone only avoids descending into a folder for
  a rule that ends in a slash; the rules written in 1.7.6 left out that form,
  so an excluded folder still cost a full listing and could still report
  errors from inside itself.

## 1.8.0

- New Advanced setting **Parallel WebDAV requests**, default 16. A share has
  to be listed one folder at a time, so scanning is a matter of round trips
  rather than bandwidth, and running more of them at once is the most
  effective thing available. The old fixed value was 8.
- Copying a confirmed list of files over WebDAV no longer lists the
  destination first. The list already says exactly what to move, so that
  listing was the whole cost of the operation for nothing.

## 1.7.7

- Removed the `Config file not found - using defaults` notice from every
  WebDAV command. The backend is configured through the environment on
  purpose, so there is nothing to put in a config file, but rclone announces
  the absence each time it runs. It now gets an empty one to find.

## 1.7.6

- Fixed **Skip within this pair** and the global exclude list being ignored
  over WebDAV. The settings are written the way rsync reads them, where
  excluding `Drafts` excludes the folder and everything in it. rclone reads a
  bare name as a file pattern, so those lines matched nothing and the folders
  synced anyway. Each pattern is now written in both forms.
- An include list over WebDAV blocked less than it should have, for the same
  reason.

## 1.7.5

- A WebDAV run no longer looks frozen while it works. Listing a share takes
  one request per directory, so the scan for one-sided items can run for
  minutes on a large tree. It now says what it is doing before it starts,
  and rclone reports progress every 30 seconds instead of having its output
  thrown away.
- Connection and transfer timeouts are set, so a connection that dies ends
  the run with something to read rather than waiting for ever.

## 1.7.4

- Fixed the completed WebDAV address not actually reaching rclone. The
  address was handed over before the checks that finish it ran, so the log
  showed the corrected address while the transfer used the original one and
  failed with the same complaint as before.

## 1.7.3

- The WebDAV address can now be just your Nextcloud address, such as
  `https://cloud.example.com`. The endpoint is always
  `<address>/remote.php/dav/files/<user>` and the app knows both halves, so
  it builds the rest and logs what it used. A full address still works, as
  does the older `/remote.php/webdav` one, which is the same base with the
  wrong tail.

## 1.7.2

- A WebDAV address that is not the files endpoint is now refused at the start
  of the run, naming the address it wants. Nextcloud also shows an older
  `/remote.php/webdav/` address that looks equally plausible and does not
  work, and rclone only said so once per folder pair.
- **Base folder** over WebDAV is a path inside the share, not a path on the
  server disk. A leading slash is stripped and the log says what was used.
- Every run now prints the remote each folder pair resolved to, so a wrong
  base folder is visible rather than something to infer from a failure.
- An address that is not https is refused; plain http is warned about.
- A failed transfer named rsync even when rclone was doing the work.

## 1.7.1

- Fixed WebDAV runs failing immediately with exit 1 and no explanation. The
  scan for deletion candidates reports a non-zero status whenever the two
  sides differ, which is the normal case, and that was ending the run before
  anything had been logged. The equivalent SSH scan never hit this because
  its output passes through a filter that masks the status.

## 1.7.0

- The remote side can now be a **WebDAV share**, which is how to reach
  Nextcloud. Set **How to connect** to WebDAV and give it the address, a
  username and an app password.
- Existing setups are untouched. **How to connect** defaults to SSH and
  nothing else changed for it.
- Reaching Nextcloud over WebDAV goes through Nextcloud itself, so it sees
  every change as it happens. Copying files into its storage directly needs
  an `occ files:scan` afterwards; this does not.
- WebDAV stores a password, unlike SSH. Use an app password rather than your
  account password. The app writes it to no file of its own, and the
  documentation is explicit about where it does live.
- **Remove leftover folders** has no effect over WebDAV. It exists for an
  rsync rule that does not apply there.

## 1.6.0

- Each review row now carries the first couple of filenames it stands for.
  A row reading "Work (1 file)" named a folder and hid the one thing worth
  knowing; it now names the file. Home Assistant renders them once the
  integration is on 1.5.0 or newer.

## 1.5.0

- Deletion candidates can now be reviewed folder by folder, and each folder
  can be kept or deleted rather than the whole list at once.
- Added **Keep**, which copies a candidate to the side that is missing it.
  Until now the only outcomes were deleting everything or leaving it, so
  anything left alone came back on every later run.
- The review list is grouped by folder, at the deepest level that still
  fits on screen. Grouping is only how it is shown: acting on a folder
  touches the recorded candidates inside it and nothing else.
- Deletions are re-checked as they are applied. Anything that has since
  appeared on the other side is left alone and reported.
- New `--resolve` option applies decisions recorded by Home Assistant.
- The state file gained `pending_groups`. The old flat `pending` list is
  still written, capped, so an older integration keeps working.

## 1.4.0

- Sync logs now say what happened in words instead of rsync codes. A line
  that read `<f..tp..... Photos/2020/IMG_4821.jpg` now reads
  `up   timestamp  Photos/2020/IMG_4821.jpg`, and every direction ends
  with a count: `[Photos up] 12 new, 3 updated, 1847 timestamp-only`.
- Added a warning when most of a run is timestamp-only. That means the
  destination is not keeping the times or permissions it is given, so
  unchanged files are re-sent on every run. The log now names the problem
  and points at the documentation instead of leaving it buried.
- Test runs are the main beneficiary: they always itemise, so they were
  the most likely place to meet the codes and the least likely place to
  want them.

## 1.3.1

- Added the Apache License 2.0. The repository previously shipped without
  a license file, which left its terms unstated. It is now the same
  license Home Assistant itself uses.

## 1.3.0

- The leftover-folder clean-up added in 1.2.2 is now a setting,
  **Remove leftover folders**, and it is off by default. With it off the
  sync behaves as it did before: a confirmed folder holding ignored files
  stays put, and the run says so and names it. Turn the setting on to
  have those folders removed for good.

## 1.2.2

- Actually fixed "cannot delete non-empty directory". The `--force` in
  1.2.1 did not help: rsync refuses because the leftover files are
  protected, not merely because the folder is not empty. A confirmed
  deletion now removes the folders rsync names, and only those. Excluded
  files anywhere else are still left alone.

## 1.2.1

- Fixed "cannot delete non-empty directory". A folder you confirmed for
  deletion was left behind whenever excluded clutter such as `.DS_Store`
  or `@eaDir` was still inside it, and it then came back asking for
  confirmation on every later run. Confirmed deletions now take that
  clutter with them. Excluded files elsewhere are still left alone.

## 1.2.0

- Added a **Deletion protection** setting. It is on by default and is
  what stops a sync removing anything on its own: items on one side
  only are listed and left for you to confirm. Turn it off and every
  run deletes as it goes, with nothing to confirm. Nothing changes
  unless you turn it off, and you can turn it back on at any time.

## 1.1.1

- Silenced a Supervisor deprecation warning by asking for
  `homeassistant_config` instead of `config`. The folder is pinned to
  the same place inside the app, so nothing else changes.

## 1.1.0

**Your settings are reset by this update.** Note down your server
details and folder pairs before updating, then enter them again
afterwards.

- The options screen is now grouped into Source server, Syncing,
  Folders and Advanced, instead of one long list.
- Because the settings moved into groups, every one of them has a new
  name internally, and the Supervisor cannot carry the old values
  across. In YAML a setting is now written as `source.remote_host`
  rather than `remote_host`.
- Labels lost their prefixes now that the group says what they are:
  "Remote server" became "Address", "SSH port" became "Port".

## 1.0.14

- The sync script now says in its header that it belongs to this app,
  where to find the documentation, and that the copy in
  `/config/scripts/` is replaced on every start.

## 1.0.13

- The shared log is now kept by age rather than by line count. A new
  `log_keep_days` setting decides how far back it goes, 14 days by
  default, and the file is capped at 1 MB as a backstop.

## 1.0.12

- Pointed the automation notes at the worked examples in the integration
  documentation.

## 1.0.10

- Every run now ends with a summary of what was left alone and where,
  instead of only pointing at the report file.

## 1.0.9

- Added a `dry_run` setting. While it is on, every run reports what it
  would do without copying or deleting anything, including runs started
  from Home Assistant.

## 1.0.8

- The settings now show readable names and an explanation of what each
  one does, instead of the raw option keys.

## 1.0.7

- Renamed the `rsync_verbosity` setting to `sync_log_verbosity`.
- Added a `changes` level, which shows what changed about each file.
  With six levels the setting now renders as a dropdown rather than a
  row of radio buttons.

## 1.0.6

- Added a `sync_log_verbosity` setting, so you can choose between totals only,
  one line per file, or live progress while a sync runs.

## 1.0.5

No functional changes. Released so the version in `config.yaml` lines up with
the GitHub release tag.

## 1.0.4

- The sync script is now placed at `/config/scripts/media-sync.sh` on every
  app start, so it is there to run by hand without copying it first.

## 1.0.3

- Added a shared activity log at `/config/media_sync/media-sync.log`, written
  by both the app and the integration, so you can see what was run and who
  asked for it. Recent activity is replayed into the Log tab on each run.
- Added a `log_level` setting.
- Dropped the 32-bit architectures. Home Assistant has deprecated 32-bit
  systems and their base images no longer build.
- Build from the Dockerfile again instead of pulling a prebuilt image, so the
  app installs before any image has been published.

Versions 1.0.1 and 1.0.2 were tagged on GitHub but never reached anyone as app
versions, because the version in `config.yaml` had not been bumped along with
them.

## 1.0.0

First release.

- Two-way sync between a remote server and the local media library, keeping
  whichever copy of a file is newer.
- Nothing is deleted without confirmation. Items present on only one side are
  listed and left alone.
- Folder pairs, include list and exclude patterns configurable in the settings.
- SSH key generated on first start; the public half is printed to the log.
