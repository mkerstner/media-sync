# Media Sync

Keeps your media library and a remote server in sync, in both directions.

Each run compares the two sides and copies whichever copy of a file is newer.
Nothing is deleted unless you ask for it. By default, anything that exists on
only one side is listed and left alone, and the Media Sync integration asks you
before it goes. That protection can be turned off if you would rather each run
just got on with it.

It works with any server you can reach over SSH — a NAS, a VPS, a rented
storage box.

There are three ways to start a sync, and they all do the same thing:

- **From the UI.** Install the Media Sync integration and you get buttons and
  status you can put on a dashboard. This is the easy way.
- **From an automation.** The integration adds actions you can call on a
  schedule or from any trigger, with a choice of direction and a dry-run
  option. Worked examples are in the
  [integration README](https://github.com/mkerstner/media-sync-integration#automations).
- **From a terminal.** The app drops a copy of the sync script at
  `/config/scripts/media-sync.sh`, which runs on its own with no Home
  Assistant involved. See the last section.

However you start it, the outcome is recorded in the same place, so a run you
kick off by hand still shows up in Home Assistant.

## Is it secure?

Everything travels over an encrypted connection, whichever protocol you pick:
SSH, the same one SFTP and SCP use, or HTTPS for WebDAV.

### Over SSH

- **Your files are encrypted on the way.** Nothing is sent in the clear between
  Home Assistant and the remote server.
- **No passwords, anywhere.** The app logs in with a key pair. The private half
  is created on your own machine, stays in `/ssl/media_sync/` where only root
  can read it, and never appears in the interface, the logs, or a diagnostics
  download. Only the public half is given to the server.
- **The server's identity is pinned.** The first connection records the
  server's fingerprint in `/ssl/media_sync/known_hosts`. If it ever changes,
  the sync stops instead of handing your files to whatever answered. That trust
  is established on the first connection, so do the setup on a network you
  trust.
- **Password login is switched off** for these connections, so a run can never
  quietly fall back to something weaker, or sit there waiting on a prompt.

### Over WebDAV

WebDAV has no equivalent of a key pair, so this one **does** store a password.
That is a real difference from SSH, and worth knowing before you choose it.

- **Use an app password, never your account password.** In Nextcloud, create
  one under **Settings, Security, Create new app password**. It can be revoked
  on its own without changing your login, and it keeps working when two-factor
  authentication is on.
- **Use an https:// address.** WebDAV over plain http would send the password
  and your files in the clear.
- **The app writes the password to no file of its own.** It is handed to the
  transfer tool through the environment, in the obscured form that tool
  expects, so it appears in no command line and no config file. It does live in
  the app settings, which the Supervisor stores, and that is the honest limit
  of this.
- **It never reaches the logs** or a diagnostics download.

## Setup

1. Go to **Settings → Apps → ⋮ → Repositories** and add
   `https://github.com/mkerstner/media-sync`.
2. Find **Media Sync** in the store and install it.
3. Choose **How to connect** and fill in its section of the settings - see
   [Connecting over SSH](#connecting-over-ssh) or
   [Connecting to Nextcloud](#connecting-to-nextcloud-or-any-webdav-share)
   below.
4. Start it once. It drops a copy of the sync script at
   `/config/scripts/media-sync.sh`. Over SSH it also creates its key pair and
   prints the public key to its log - give that key to the server, then start
   the app again.
5. Install the **Media Sync** integration to get buttons, status and the
   deletion confirmation. It comes from the Marketplace: **Settings →
   Marketplace → Add from link**, enter `mkerstner/media-sync-integration`, and
   install **Media Sync**.

## Connecting over SSH

Set **How to connect** to SSH and fill in three fields: the server's
**Address**, the **Username** to log in as, and the **Port** (usually 22).
There is no password field, on purpose: the app logs in with a key pair of its
own (see [Is it secure?](#is-it-secure) for why).

**The key pair.** The first start with SSH selected creates it: an ed25519 key
in `/ssl/media_sync/remote.key`, with the public half next to it in
`remote.key.pub`. A setup that started out on WebDAV gets its key on the first
start after switching to SSH. The private half never leaves that folder.

**Where to find the public key** - any of these, whenever you need it:

- the app's **Log** tab, which prints it on every start;
- the **Media Sync** device in Home Assistant (with the integration from
  1.12.0): **Settings → Devices & services → Media Sync**, under *Diagnostic*,
  the entity **SSH public key** - open it to copy the key. It appears after the
  first run over SSH;
- the file `/ssl/media_sync/remote.key.pub`, for example through the Samba
  share `ssl` or a file editor app.

It is one line that starts with `ssh-ed25519` and ends with `media-sync`.

**Giving it to the server.** Add that line to the file
`~/.ssh/authorized_keys` of the account the app logs in as. From a computer
that can already log in there:

```
echo 'ssh-ed25519 AAAA... media-sync' >> ~/.ssh/authorized_keys
```

`~/.ssh` must belong to that account and allow nobody else in (`chmod 700
~/.ssh`, `chmod 600 ~/.ssh/authorized_keys`), or the server ignores the file.
Many NAS systems also have a page in their web interface for adding SSH keys.

**What the server needs.** An SSH login for that account, and `rsync`
installed - the app runs rsync on both ends. Most NAS systems and Linux
servers have it.

**The first connection** records the server's fingerprint, and later runs
refuse a server whose fingerprint has changed. If the server was reinstalled
on purpose, remove its line from `/ssl/media_sync/known_hosts`, and the next
run records the new one.

**A new key.** Delete `/ssl/media_sync/remote.key` and `remote.key.pub`, start
the app, and give the new public key to the server. Then remove the old line
from `authorized_keys` there: as long as it stays, the server still accepts the
old key from anyone holding a copy of it.

## Connecting to Nextcloud, or any WebDAV share

Set **How to connect** to WebDAV and fill in three fields.

**WebDAV address.** The address of your Nextcloud is enough:

```
https://cloud.example.com
```

The endpoint is always `<address>/remote.php/dav/files/<user>`, and the app
knows both halves, so it fills in the rest and says in the log what it used.
Pasting the full address that Nextcloud prints at the bottom left of its Files
page works just as well.

Use `https://`, never `http://`.

**WebDAV username.** Your account name on that server.

**WebDAV password.** Create an app password rather than using your account
password: **Settings, Security, Create new app password**. Nextcloud shows it
once, so copy it straight into the app. An app password can be revoked on its
own, and it keeps working with two-factor login.

The folder pairs work exactly as they do over SSH, with one difference worth
being deliberate about: **Base folder** is a path *inside the share*, not a
path on the server disk. Over SSH it might be `/home/data/nas`; over WebDAV
that same setting means a folder called `home/data/nas` in your Nextcloud
Files. Usually it should be empty, or the name of one folder.

A leading slash is meaningless here, so the app strips it and says in the log
what it settled on. Every run also prints the remote each pair resolved to, so
a wrong base folder shows up as a line you can read rather than a failure you
have to interpret.

### First check what the folder actually is

Open **Settings, Administration, External storage** in Nextcloud and see
whether the folder you are about to sync is listed there.

If it is, do not sync it over WebDAV. An external storage folder is not stored
by Nextcloud - it is a view onto something else, reached over SFTP, SMB, S3 or
similar. Syncing it over WebDAV means every listing becomes an HTTP request
that Nextcloud turns into operations against that other system, and every byte
travels twice:

    Home Assistant -> WebDAV -> Nextcloud -> SFTP -> the real storage

Point this app at the real storage instead. Over SFTP that is the SSH
transport, which is faster by a wide margin, preserves timestamps and
permissions properly, and needs no password. Nextcloud goes on serving the
same files to your other devices, because it is the same filesystem either
way - nothing about your Nextcloud setup has to change.

It also avoids a class of failure that belongs to the middle layer rather than
to either end. Names that a filesystem stores in one Unicode form are not
always handed back by Nextcloud's external storage in the form it will accept
again, so a folder lists successfully and then cannot be opened. Reaching the
storage directly, there is no translation to get wrong.

WebDAV is the right choice when the files really are Nextcloud's own.

### Why this is the right way to reach Nextcloud

Syncing files into Nextcloud's storage directly, behind its back, leaves its
database unaware of them until someone runs `occ files:scan`. WebDAV goes
through Nextcloud itself, so it sees every change as it happens. There is
nothing to rescan.

### What differs from SSH

- **Remove leftover folders** does nothing. It exists because rsync refuses to
  delete a directory that still holds excluded files; WebDAV transfers have no
  such rule.
- **Per-file log lines look different.** The plain-word rendering described
  under Logs applies to the SSH transport. WebDAV runs report in the transfer
  tool's own wording, which is already readable, and the end-of-run counts are
  not produced.
- **Large uploads.** Nextcloud chunks uploads at 10 MiB by default. If you move
  large video files regularly, raising that on the Nextcloud side improves
  throughput. That is a Nextcloud setting, not one this app can change.

Everything else is the same: both directions, newest wins, test runs, include
and exclude rules, deletion protection, and the folder-by-folder review.

### What the scan reports while it runs

A WebDAV scan has to ask the server about one folder at a time, so on a large
share it runs for a while. Every thirty seconds it says where it has got to:

```
2026-09-05 15:24:50 [Photos push] compared 5114 items so far
```

Nothing is transferred while scanning, so there is no byte counter - and no
percentage either: the tool underneath reports the total as whatever it has
reached so far, so its own "100%" would read true from the very first line.

Everything else it prints is left out, because a scan has one useful answer and
the app states that itself in the lines that follow. In that tool's vocabulary
*every* difference is an error - a file on one side only, two files of
different sizes, two files whose hashes disagree - because that is how it tells
whatever called it that the two sides are not identical. So a first run used to
end on:

```
NOTICE: Failed to check with 4530 errors: last error was: 4530 differences found
```

Nothing failed there. That is the number of items the review is about to ask
you about, and it is now said in those words instead.

Three things are never filtered out: a folder that could not be read, an item
that could not be compared, and anything meaning the answer cannot be trusted
at all - a wrong address, a refused password, a server that did not answer.
Those are rewritten into plain words rather than dropped.

Run with `--verbose` to see the tool's own output untouched.

### When some items cannot be transferred

A run that fails on individual items now finishes the rest of them, names what
it could not handle, and reports the run as failed at the end. One unreadable
path used to stop every other file, and every later folder pair, from syncing
at all.

Over WebDAV, the shape to look out for is a folder that lists successfully and
then cannot be opened: `error reading source directory: directory not found`
against a folder you can see perfectly well in a browser.

Check first whether that folder is **external storage** rather than storage of
Nextcloud's own - see above. A name that arrives through that layer is not
always handed back in the form it will be accepted in again, which is exactly
what a folder that lists and then vanishes looks like. Syncing the underlying
storage directly avoids the translation entirely, and is faster besides.

Do not start renaming files over this. Nextcloud's own clients read these
names without trouble, so the names are not the problem, and normalising them
in bulk is a large change made on a guess.

**When only a date cannot be set**, the run is not reported as failed. Over
WebDAV the date is corrected on its own once the content has turned out to be
the same on both sides, so nothing is missing. The log names the files:

```
[Documents push] the date of 1 file(s) could not be set - their content is the same on both sides, so nothing is missing:
      Work/export.csv - couldn't set modified time: 403 Forbidden
```

With `403 Forbidden` as the reason, it is usually a web application firewall in
front of the server; the next section has a rule for it.

### When the server will not list a pair at all

Sometimes the server answers the very first request for a pair with a refusal,
such as `403 Forbidden`, or cannot be reached. There is then nothing to compare,
and from 2.5.2 the pair is simply not synced that time:

```
[Documents pull] the server would not list this pair: webdav root 'Documents': error reading source root directory: couldn't list files: 403 Forbidden
[Documents] not synced this time - the next run tries it again
```

- Nothing is copied in either direction, because without the comparison a
  copy could put back the very files the review is asking about.
- What was waiting in the review stays there and stays held.
- The pair is not recorded as synced, so the next run compares it again rather
  than skipping it as unchanged.
- The run is reported as failed, naming the pair.

Earlier versions took the empty answer at face value: the review was cleared,
the pair was recorded as synced, and the refusal was counted as several items
that "could not be transferred".

If it happens again and again, the cause is on the server. For external
storage, the Nextcloud log at the time of the run usually says why the storage
could not be opened.

If the Nextcloud log has **nothing** at that time, the request was stopped
before it reached Nextcloud - typically by a **web application firewall**
(such as ModSecurity with the OWASP Core Rule Set) in front of it. rclone asks
for a folder listing with a small XML request body but no `Content-Type`
header, and the Core Rule Set refuses requests that carry a body without one.
Nextcloud's own apps send the header, so they keep working. To confirm, list a
folder with and without the header:

```
curl -u <user> -X PROPFIND -H "Depth: 1" -H "Content-Type:" --data-binary "<d:propfind xmlns:d='DAV:'><d:prop><d:resourcetype/></d:prop></d:propfind>" -o /dev/null -w "HTTP %{http_code}\n" https://<server>/remote.php/dav/files/<user>/
curl -u <user> -X PROPFIND -H "Depth: 1" -H "Content-Type: application/xml" --data-binary "<d:propfind xmlns:d='DAV:'><d:prop><d:resourcetype/></d:prop></d:propfind>" -o /dev/null -w "HTTP %{http_code}\n" https://<server>/remote.php/dav/files/<user>/
```

`403` for the first and `207` for the second means the firewall is the cause.
Its log names the rule - with Core Rule Set 4.30 it is 920340, "Content-Type
header missing from request with non-zero Content-Length".

Rather than switching that rule off for the whole site, lift it for rclone's
folder listings and date changes only, and have their body read as XML so it is
still inspected:

```
# Media Sync: rclone lists Nextcloud folders (PROPFIND) and corrects the date
# of a file (PROPPATCH) with an XML body but no Content-Type header, which CRS
# rule 920340 refuses. For exactly those requests, skip 920340 and have the
# body parsed as XML instead, so the WAF still inspects it.
SecRule REQUEST_METHOD "@rx ^PROP(?:FIND|PATCH)$" \
    "id:10002,\
    phase:1,\
    pass,\
    nolog,\
    t:none,\
    chain"
    SecRule REQUEST_FILENAME "@beginsWith /remote.php/dav/files/" \
        "t:none,\
        chain"
        SecRule &REQUEST_HEADERS:Content-Type "@eq 0" \
            "t:none,\
            chain"
            SecRule REQUEST_HEADERS:User-Agent "@beginsWith rclone/" \
                "t:none,\
                ctl:requestBodyProcessor=XML,\
                ctl:ruleRemoveById=920340"
```

- Load it **before** the Core Rule Set, as with any rule exclusion, and give
  it an id that is free on your server. Loaded after it, the removal comes
  too late and the request is still refused.
- If the log names a different rule, put that id in the last line.
- Until 2.9.3 the rule given here covered folder listings only. Replace its
  first line, `SecRule REQUEST_METHOD ...`, with the one above.

To check it, repeat the first command with `-A "rclone/v1.73.1"` added: it
should now get `207`, while the same command without it still gets `403`.

### If a WebDAV sync is slow

WebDAV has no way to ask for a whole tree at once, so a share is listed one
folder at a time. That makes scanning a matter of round trips rather than
bandwidth, and the things that help are the ones that reduce or overlap them:

- **Skip folders that have not changed**, under Advanced and on by default,
  is the one that helps most when there is nothing to do. Nextcloud gives a
  folder a new tag whenever anything inside it is updated, and the change
  carries up to the parent folders, so one question against the top of a pair
  answers whether anything below it moved. A run with nothing to sync then
  finishes in seconds rather than walking the tree to discover that.

  The local side is checked too, by looking for anything modified since the
  last sync - which catches deletions as well, because removing a file moves
  the time on the folder that held it.

  Anything uncertain counts as changed. A tag that cannot be read, a pair that
  has never synced, a folder that is missing: all of those fall back to the
  full scan, so the cost of being wrong is a slow run rather than a missed
  one.

- **How deep to look for changes**, under Advanced, decides what happens once
  something *has* changed. The app follows the change down the tree, one
  request per changed folder, until it reaches the folder the change is in,
  and compares only that. This setting is how far down it may follow: at 0
  the whole pair is compared however small the change was, at 1 it stops at
  the folders directly below the pair, and so on. New installs start at 10.
  Before 2.8.0 the default was 2, and an install from then keeps that - Home
  Assistant does not change stored settings on an update - so raise it to 10
  if yours is still at 2.

  A shallow setting is expensive in a big tree. A change below the last level
  it looks at takes the whole folder at that level with it - one changed file
  deep inside a folder of 19,000 compares all 19,000, in both directions.
  Following the change down costs a handful of quick requests instead.

  A folder the app has no record of yet - a new one, or one it never had a
  reason to look into - is looked into all the same, together with everything
  below it, so the whole branch is learned in one go. That run is slower and
  says so ("N server folders looked at for the first time"); the next change
  in that branch is narrowed to its own folder. To keep the check from ever
  costing more than it saves, it makes at most 1,000 requests per pair and
  run; whatever it does not reach is compared whole and looked at on a later
  run.

  Anything it cannot work out - a name it cannot decode safely, a folder the
  server will not answer for - falls back to comparing that branch in full,
  and a folder it could not look into is named in the log with what the server
  answered. A folder that has gone from the server is named, so its
  counterpart here is compared and the deletion offered.

  Folders the sync leaves out are left out of the check too - the pair's own
  excludes and the general ones alike, read the same way the sync reads them.
  A pair that excludes a folder holding another pair (such as a "Documents"
  pair over the whole share that excludes `/Media/`) is therefore not
  disturbed by changes in that folder: an upload there changes nothing the
  pair syncs.

  The log says what each narrowed comparison covers:

  ```
  [Documents] comparing only what changed: 1 on the server
        covers Alex/Documents/Courses/2026/Week 3 (only the files directly in it)
  ```

  That setting is about the server. The Home Assistant side is narrowed too,
  and needs no setting: one walk of the local folder finds everything whose
  time has moved since the last sync, and the folders those sit in are added
  to the comparison. Deleting a file moves the folder holding it, deleting a
  folder moves its parent, and editing a file moves the file - taking the
  folder in each case covers all three. When something came or went directly
  in the pair folder, the names at its top are compared with the ones on
  record from the last sync, and only those are added.

  The answers are added together, with the items still waiting for a decision
  and anything that did not go through last time, so a run compares what
  moved on the server, what moved here, and what is still open - and nothing
  else. Past two hundred folders they are rolled up to their parents rather
  than abandoned. The log says which it was:

  ```
  [Media] comparing only what changed: 2 folder(s) changed here, 1 on the server, 84 item(s) waiting for a decision
  [Documents] comparing the whole pair - there is no record of an earlier sync to compare against yet
  ```

  The whole pair is compared on the first run, on a `--full` run, when the
  include list is in use, or when the server does not answer - and the line
  says which.

- **Parallel WebDAV requests**, under Advanced, decides how many of those
  round trips happen at once. It defaults to 16.

  Raise it if the folders really are Nextcloud own storage. **Lower it, a
  long way, if they are external storage** - see above. Each request there
  makes Nextcloud open a connection to whatever is behind it, and those are
  usually limited, often to around ten at once. Ask for more than the limit
  and requests start failing for want of a connection, which surfaces as a folder that lists and
  then cannot be opened. Try 2 or 3 and see whether the failures stop.
- **Use HTTP/1.1 for WebDAV**, under Advanced and on by default, decides how
  those round trips are carried.

  Over HTTP/2 they all share one connection, and a server puts a limit on how
  many requests one connection may carry. A deep tree runs to thousands, so the
  limit is reached partway through and the server closes the connection, taking
  every request still in flight with it:

  ```
  http2: server sent GOAWAY and closed the connection; LastStreamID=6623,
  ErrCode=unknown error code 0xfffffc7a, debug="The user callback function failed"
  ```

  That code is nghttp2's "callback failure", so it is the Apache in front of
  Nextcloud giving up on the connection rather than the app giving up on a
  request. **Lowering Parallel WebDAV requests does not help**: the limit counts
  requests over the life of one connection, not how many run at once. HTTP/1.1
  spreads the same work over a pool of connections and recycles them as it goes.

  Nothing is deleted because of it. A folder whose listing failed is reported as
  unreadable, and everything inside it is held back from the review until it can
  be read.

- **Exclude what you do not sync.** Anything not excluded is walked in full,
  every run, even if nothing in it ever changes.
- **Point the pair at a smaller folder**, or use the include list, rather than
  pairing with the root of a large share.
- **Sync one direction at a time** while you are measuring. Each direction
  walks the tree independently.
- On the Nextcloud side, a single folder holding many thousands of entries is
  slow to list no matter what this app does. Splitting it up helps more than
  any setting here.

## Settings

The options screen is grouped into sections. In YAML the same grouping applies,
so a setting is written as `ssh.host` rather than `host`.

### Connection

| Setting | What it does |
| --- | --- |
| `source.protocol` | `SSH` or `WebDAV`. Decides which of the two sections below is used; the other is ignored. |
| `source.remote_base` | Folder the remote paths are counted from. Leave empty to start at the top. Over SSH that is the login's home folder; over WebDAV it is a folder inside the share, never a path on the server's disk. |

### SSH connection

Used only when `source.protocol` is `SSH`.

| Setting | What it does |
| --- | --- |
| `ssh.host` | Hostname or IP of the server. |
| `ssh.user` | The account to log in as. |
| `ssh.port` | SSH port. Usually `22`; some storage providers use another, such as `23`. |

### WebDAV connection

Used only when `source.protocol` is `WebDAV`.

| Setting | What it does |
| --- | --- |
| `webdav.url` | The address of your Nextcloud. The rest of the WebDAV path is worked out from the username. |
| `webdav.user` | The account name on that server. |
| `webdav.password` | An app password, not your account password. |

### Syncing

| Setting | What it does |
| --- | --- |
| `direction` | `both` compares the two sides and keeps whichever file is newer. `pull` only brings files down, `push` only sends them up. |
| `new_files` | What happens to a file that is new on one side. `copy` puts it on the other side without asking, `ask` has it wait for a decision like a deletion does. Not set, an install that started with 2.9.0 or later copies, and an older one keeps asking. See [New files and deleted ones](#new-files-and-deleted-ones). |
| `delete_protection` | **On by default.** Nothing is deleted while it is on; what was deleted on one side is listed for you to confirm. Turn it off and every run deletes as it goes. |
| `force_removal` | **Off by default.** A confirmed folder that still holds ignored files cannot be removed by the sync and keeps coming back. Turn this on to remove those folders for good. |
| `dry_run` | Report what would happen without changing anything. Applies to every run while it is on, including ones started from Home Assistant. |
| `include_dirs` | If you fill this in, only these top-level folders are synced. Leave empty for everything. |
| `exclude_patterns` | Things to never sync, such as system clutter and temporary files. |

### Advanced

| Setting | What it does |
| --- | --- |
| `log_level` | How much detail the app itself prints. `info` by default; set `debug` when something is not behaving. |
| `sync_log_verbosity` | How much the sync itself prints. See below. |
| `log_keep_days` | How many days of activity to keep in the shared log, and in the list of processed files. `14` by default. |

### Folders

`folders` sits outside the sections. It is a list of entries, which is already
as deeply nested as the Supervisor allows, so it cannot live inside one.

```yaml
folders:
  - name: Media
    remote: Media
    local: /media/Media
    exclude: ""
  - name: Documents
    remote: "."
    local: /media/Documents
    exclude: /Media/
```

- `remote` is relative to `remote_base`. Use `"."` for the whole of it.
- `exclude` is a comma-separated list that applies to this entry only. That is
  how the `Documents` entry above keeps its hands off `/Media`.

### `sync_log_verbosity`

How much the sync prints while it runs. Everything it prints ends up in the
Log tab and in the shared log file.

| Value | What you see |
| --- | --- |
| `quiet` | Nothing but errors. |
| `summary` | How many files moved in each folder, and [which ones](#which-files-were-processed) at the end of the run. During a long transfer over WebDAV, a line on how far it is every five minutes. The default. |
| `files` | One line per file as it is transferred, plus the totals of rclone or rsync: how much data, how long it took. |
| `changes` | Every file, in plain words: whether it was added, updated, or only re-stamped. See [What the file lines mean](#what-the-file-lines-mean). |
| `progress` | Every file, plus how far along the run is. |
| `debug` | Everything, including why rsync decided to transfer each file. |

`progress` shows a live percentage and transfer rate, which is useful while
watching the Log tab during a big first sync. It also writes far more than the
other settings, so the shared log fills up and gets trimmed sooner. `files` is
usually the better everyday choice if you want to see what moved, and
`changes` when you want to know why something was copied again.

A dry run always itemises every change regardless of this setting — that is
the point of a dry run.

### Patterns

`include_dirs` and `exclude_patterns` accept the same kind of patterns rsync
uses. A leading `/` pins a pattern to the top of that folder, otherwise it
matches at any depth. A trailing `/` matches folders only.

Lock files of open documents are always left out, whatever the list says:
`.~lock.<name>#` from LibreOffice and `~$<name>` from Microsoft Office. They
exist only while a document is open, so they would be copied as new files and
then asked about as deleted ones. One that an earlier version copied stays
where it is; delete it by hand.

Excluded things are protected from deletion on their own account: a
confirmed deletion never goes hunting for them elsewhere in the tree.

That protection has a side effect. A folder you confirmed for deletion
cannot be removed while ignored files are still sitting inside it, so it
survives and comes back asking for confirmation on the next run. Turning
on `force_removal` clears those folders out, and only those.

## Logs

Open the **Log** tab of the app. Because the app runs once and stops, it also
replays the last 50 lines of recent activity before each run, so you see how
you got here rather than just the run in front of you.

Both halves write to the same file, `/config/media_sync/media-sync.log`:

```
2026-08-21 13:36:02  action  sync (both directions) requested by Alex
2026-08-21 13:36:03  run     started
2026-08-21 13:36:05 [Documents pull] 3 item(s) present in the destination but not the source:
      Notes/draft.md
      Notes/old.md
      x.txt
2026-08-21 13:36:51 [Documents pull] not confirmed - 3 item(s) left alone
2026-08-21 13:40:14 Done
2026-08-21 13:40:14 5 item(s) exist on one side only and were left alone:
      Documents pull - Notes: 2 files, on Home Assistant only
      Documents pull - top level: 1 file, on Home Assistant only
      Media push - Photos/2022: 2 files, on the server only
2026-08-21 13:40:14 Full list: /config/media_sync/deletions.txt
2026-08-21 13:40:14 Decide on them under Settings > Repairs in Home Assistant.
2026-08-21 13:40:14 2 file(s) processed:
      21 Aug 13:37   Downloaded   Documents/Work/report.xlsx
      21 Aug 13:39   Uploaded     Media/Photos/2026/IMG_2041.jpg
2026-08-21 13:40:15  run     finished
```

`action` lines come from Home Assistant and record what was asked for and by
whom. `run` lines bracket each run, and everything between them is the sync
itself.

Entries older than `log_keep_days` are removed each time the app starts, and an
entry keeps its indented detail lines with it. As a backstop the file is also
capped at 1 MB — past that, what is there is moved aside to `media-sync.log.1`
and a fresh log is started. Both matter because `/config` is included in your
backups.

### Which files were processed

Every run that did something ends with a plain list: when, what, and the file
with the name of its folder pair in front.

```
4 file(s) processed:
      28 Dec 10:20   Downloaded   Media/Phone Uploads/2026/12/IMG_2041.jpg
      28 Dec 10:21   Uploaded     Documents/Work/2026/report.xlsx
      28 Dec 10:21   Deleted      Documents/Work/2026/old-draft.pdf
      28 Dec 10:22   Failed       Documents/Work/2026/export.csv - Failed to copy: 507 Insufficient Storage
```

`Downloaded` came from the server, `Uploaded` went there. Files that answers
from the review were carried out for are listed too. Files that were only
compared are not, nor those of which only the date was corrected, and a run that
changed nothing has no list. The log names up to 200 files per run; `quiet`
names none.

The files of all runs are in `/config/media_sync/history.tsv`, whatever the log
level - for as long as the log is kept (`log_keep_days`), and at most 20,000 of
them. One line per file, the latest last, separated by tabs: the time in seconds
since 1970, `uploaded`, `downloaded`, `deleted` or `failed`, the folder pair, the
path, and the reason for a failure. A file that fails on every run is in there
once, until something else becomes of it. Over SSH the time is that of the end
of the transfer, because rsync does not say when it was done with each file, and
a failed file is named by its whole path.

A run that is stopped in the middle of a transfer does not get to write down
what that transfer had copied until then.

The [integration](https://github.com/mkerstner/media-sync-integration) shows the
latest 50 in Home Assistant, from version 1.14.0.

### What the file lines mean

With the sync log detail set to **Changes**, and on every test run, each file
that moved gets a line:

```
  up   new        Photos/2022/IMG_4821.jpg
  down updated    Documents/notes.md
  up   timestamp  Photos/2020/20200602_151740.jpg
       new folder Photos/2022/
       deleted    Photos/old/thing.jpg
```

`up` means the file went to the remote server, `down` means it came from there.

| Word | Meaning |
| --- | --- |
| `new` | Did not exist on the other side |
| `updated` | Contents differ, so the file was copied |
| `timestamp` | Contents are identical - only the modification time or permissions differed |
| `metadata` | Nothing was copied, only attributes were adjusted |
| `new folder` | A directory was created |
| `deleted` | Removed from the destination |

Each direction then ends with a count:

```
[Photos up] 12 new, 3 updated, 1847 timestamp-only, 1 deleted
```

### When everything says "timestamp"

If most of a run is `timestamp` lines, your files are being re-sent even though
their contents already match. Nothing is lost or corrupted, but every run moves
far more data than it needs to.

It means the destination is not keeping the modification times or permissions it
is handed, so the next run finds a mismatch and sends the file again. The usual
causes:

- The destination filesystem cannot represent them - an SMB, FAT or exFAT mount
  is the common one.
- The account on the remote server is not allowed to set ownership or
  permissions.
- One side was first populated by another tool that did not preserve times.

The fix is on the destination, not in the app: mount the share with options that
preserve timestamps, or use a filesystem and account that can. Until then the
sync stays correct - it is only wasteful.

## New files and deleted ones

A file on one side only was either added there or deleted on the other side.
Nothing about the file says which - uploads usually keep the date a file was
made, so an old date proves nothing. So the app remembers, for each folder
pair, the names of the files it has seen on both sides:

| The file is on one side only and… | so it was | and the app |
| --- | --- | --- |
| is not among them | added | copies it to the other side |
| is among them | deleted on the other side | asks you |
| there is no such list yet | cannot be told | asks you |

If the list is ever wrong, the worst that happens is a question too many, or a
deleted file coming back. The app never deletes anything because of it.

**Turning it on.** `new_files` under Syncing: `copy` does the above, `ask` has
new files wait for a decision as well, which was the only way before 2.9.0. An
install from before then keeps asking until you set it to `copy`. The log names
the files that are copied:

```
[Media] 2 new file(s) on the server - copying to Home Assistant:
      Phone Uploads/2026/12/IMG_2041.jpg
      Phone Uploads/2026/12/IMG_2042.jpg
```

**The list.** It is kept in `/config/media_sync/.known-<pair>` and made by
itself, from the files on Home Assistant, the first time a pair is in step - an
existing setup needs no full comparison for it. It is kept in either setting,
so the review can say whether a file is new or gone. Files that were already
waiting when the list was made need one last answer from you. Point the pair at
another folder, and it starts a new list.

**Worth knowing:**

- A **renamed or moved** file is a new one under its new name, which is copied,
  and a deleted one under the old name, which is asked about.
- Copying **both** ways takes a run in both directions. A pull brings down what
  is new on the server and leaves what is new on Home Assistant where it is,
  without asking; a push does the reverse. The next run in both directions
  copies the rest.
- New files on the server **come to Home Assistant without asking**, so it
  needs the room for them. Exclude what should not come.
- With **deletion protection off**, new files are still copied rather than
  deleted - except in a run in one direction, which makes its target match the
  source, new files included.
- Over SSH, a new file inside a folder that was deleted on the other side waits
  together with that folder.
- A document **saved while it is being uploaded** can fail with `corrupted on
  transfer` over WebDAV. rclone then removes the server's copy and uploads the
  file again, so the summary counts it as new. If the run is cut short right
  then, the file shows up as gone from the server: choose **Copy**.

## Reviewing what was left alone

What was deleted on one side, and what the app cannot tell, it leaves alone
and records. Home Assistant then asks you what to do.

There are two answers, not one:

| Choice | What happens |
| --- | --- |
| **Keep** | The file is copied to the side that is missing it |
| **Delete** | The file is removed from the side that still has it |

Keeping is what actually clears an item. Before this existed the only options
were "delete everything" or "leave it", and anything left came back on the
next run for ever.

### Why the review is by folder

A run can turn up thousands of candidates, which nobody can review one by one.
They almost always sit in a handful of folders, so the app groups them:

```
Photos/2019/jan   412 files   on Home Assistant only
Photos/2020        38 files   on Home Assistant only
Notes               2 files   on the server only
```

The grouping adapts. It starts as specific as it can and only rolls up to a
shallower level when there would otherwise be too many rows.

Each row also carries the first couple of filenames it stands for, because a
folder name says nothing when it represents a single file.

**Grouping is only how the list is shown.** Deciding on a folder acts on the
recorded candidates inside it and nothing else - a folder holding two
candidates usually holds hundreds of correctly synced files, and those are
never touched.

From 2.5.1 a decision can also name a single file, so the review can open a
folder and let you choose file by file. A folder and the files in it can be
decided differently in the same review.

The same rows close every run in the **Log** tab, so what is waiting can be
read there as well:

```
8 item(s) exist on one side only and were left alone:
      Documents push - Private/Tax 2026: 5 files, on the server only
      Media pull - Phone Uploads/2026/10: 3 files, on Home Assistant only
Decide on them under Settings > Repairs in Home Assistant.
```

When nothing has changed since the run before, that is said in one line
instead of repeating the list.

### What the review knows about each file

From 2.6.0 the app also records what it knows about each waiting file, and the
integration (from 1.10.0) shows it next to the name, newest first:

| Detail | Where it comes from |
| --- | --- |
| **Size, modified** | The side that has the file. Copies and uploads usually keep the original time, so an old date does not prove the file has been there long. |
| **Deleted on the server** | The Nextcloud trash bin, for files that are now only on Home Assistant. Only deletions made through Nextcloud are there - not changes made directly to storage behind it, and nothing over SSH. A trash entry from before the pair was last in step is about an earlier file of the same name and is ignored. |
| **Gone from … since**, **new on … since** | Between the last time the pair was in step and the run that found the difference, on both sides and over either connection. Gone means the file was on both sides before, new that it was not (from 2.9.0, with the integration from 1.13.0). |
| **On one side only since** | The same, for a file where the app cannot tell which it is. |

Creation times are not shown: most storage does not keep them reliably.

The server is asked about a file once, when it first turns up - at most 2,000
per folder pair and run, the rest on the runs after - so a review nobody has
answered yet costs nothing extra. Files on Home Assistant are looked at afresh
each run, which costs next to nothing. Files that were already waiting before
the update get their size and date, but not when they became one-sided.

### While a decision is outstanding

A candidate is left out of the transfer entirely until you answer for it.

That matters most in **both** directions. A file you deleted on the Home
Assistant side is still on the server, so a plain merge would copy it back -
and then, if you confirmed the deletion, remove it from the server while the
copy it had just restored stayed behind. The same file would come round again
as a candidate in the opposite direction, run after run. Holding it means
neither side moves until you say which one is right.

An open review does not stop the quick change check from working. Items
waiting for a decision are carried from one run to the next: a pair where
nothing has changed is skipped and its open items stay in the review, still
held, exactly as they were. When something has changed, the comparison takes
in the waiting items along with whatever moved, so the review stays current
without the whole pair being compared. Until 2.5.0 any open item meant a full
comparison on every run until the review was empty - and in both directions
every new file waited there first, so for a library growing on both sides that
was very nearly always.

The same goes for a run in one direction only. A pull cannot answer for an
item waiting on the push side, so it keeps it in the review and leaves it
where it is, instead of copying back a file whose deletion here the review is
asking about.

When the same items turn up again unanswered, the log says so in one line
rather than listing them all again on every run.

### Before anything is deleted

A deletion is re-checked at the moment it is applied. If a file has since
appeared on the other side, it is no longer missing, so it is left alone and
the log says how many were skipped. Decisions can therefore sit unanswered
safely.

The full candidate list lives in `/config/media_sync/pending.tsv`, and your
decisions arrive as `/config/media_sync/decisions.tsv`. Both are plain text.

## Two schedules worth having

Most setups want two different things from a schedule, and they are best kept
separate.

### Little and often

A check every few minutes, to pick up whatever has just changed.

With **Skip folders that have not changed** on, a check that finds nothing to
do costs one question to the server rather than a walk of the whole share, so a
short interval is affordable in a way it was not before. Set it under the
integration's **Configure** screen - *Run a check every 5 minutes* - and leave
the direction on pull if you mainly consume what the server holds. Files that
are new on Home Assistant then wait for the next run in both directions.

Watch the **Last run duration** sensor for the first few. If a check regularly
takes longer than the gap between checks, the interval is too short for the
size of the share.

### Big and rare

A full comparison once a day, to catch anything the quick check could not see.

The quick check trusts the server when it says a folder has not changed. That
is almost always right, and there is one case where it is not: if the storage
behind a WebDAV share is written to by anything other than the server itself,
the server has no way of noticing, and will keep saying nothing has changed.
A run with `--full` ignores that answer and compares everything, and the
records the quick check works from are started afresh from it.

```yaml
automation:
  - alias: "Full media sync overnight"
    triggers:
      - trigger: time
        at: "03:30:00"
    actions:
      - action: media_sync.sync
        data:
          config_entry: 01JQ8ZK4M7WXYZ0123456789AB
          direction: both
          full: true
```

Expect it to take as long as a first run, because that is what it is doing.
Overnight is the right slot for it.

### Which to use

| | Quick check | Full sync |
| --- | --- | --- |
| How often | Every few minutes | Daily, or weekly |
| Costs | One request when nothing changed | A full walk, every time |
| Notices | Anything the server knows about | Everything, including changes made behind the server's back |

Running both is the point: the frequent one keeps things current, the rare one
makes sure the frequent one has not been quietly missing something.

## How the two halves talk

The app does one run and stops. The integration leaves the options for the next
run in `/config/media_sync/request.json`, starts the app, and reads the outcome
from `/config/media_sync/state.json`.

Anything that would have been deleted is also written out in readable form to
`/config/media_sync/deletions.txt` - whenever the list changes, not on every
run. Past 5 MB only its most recent part is kept, because it lives in
`/config` and goes into every backup.

The state file also carries what the run moved: for each folder pair and
direction, how many files were new, updated, deleted, re-sent for their
timestamps alone, or could not be transferred, with a handful of example paths.
Counts are exact, examples are capped. The integration reads it with the
**Get changes summary** action, which is worth pairing with a scheduled email.

Which files the runs processed is in `/config/media_sync/history.tsv`, see
[Which files were processed](#which-files-were-processed).

The full list of what is waiting for a decision is in
`/config/media_sync/pending.tsv`, and what is known about each item - size,
times, when it was deleted on the server, and whether it is new or gone - in
`/config/media_sync/pending-info.tsv`. Both disappear when the review is empty.

From 2.6.1 the state file also says where each folder pair lives - the folder
on Home Assistant, the folder on the server as Nextcloud's file list shows it
(or `user@host:path` over SSH), and for Nextcloud the address of its web
interface - so the review can show where a folder is and link to it.

Both transports are counted. Until 2.4.0 only rsync was understood, so a run
over WebDAV never said what it had transferred. The lines those counts are made
of are now always asked for and shown only at **Files** verbosity or above, so
the log itself is unchanged.

## Running it from a terminal

The app keeps a runnable copy of the sync script at
`/config/scripts/media-sync.sh`. It is written the first time the app starts
and refreshed on every start after that, so it is always the same version the
app itself runs. That also means **your changes to that file are overwritten** —
copy it under another name if you want to customise it.

To sync without involving Home Assistant at all, run it and pass the settings
as environment variables:

```
REMOTE_HOST=storage.example.com REMOTE_USER=username REMOTE_PORT=22 \
REMOTE_KEY=/ssl/media_sync/remote.key \
  sh /config/scripts/media-sync.sh --dry-run
```

Options: `--dry-run` to see what would happen, `--scan-only` to look for
deletions without copying anything, `--pull-only` and `--push-only` to go one
way, `--no-delete-check` to skip the deletion scan, and `--yes` to go ahead and
delete without being asked. `-q`, `-v`, `--changes` and `--progress` override
`sync_log_verbosity` for that one run.

To trigger the app instead, so it uses the settings you configured and reports
back to Home Assistant, drop a request file and start it. Home Assistant
assigns the app a slug based on the repository it came from, so look it up
rather than guessing:

```
mkdir -p /config/media_sync
echo '{"args":["--dry-run"]}' > /config/media_sync/request.json
ha addons list          # find the slug ending in media_sync
ha addons start <slug>
```
