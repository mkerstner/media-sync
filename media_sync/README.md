# Media Sync

Keeps your media library and a remote server in sync, in both directions, and
asks before it deletes anything — deletion protection is on by default and can
be turned off whenever you like.

## Two ways to connect

**SSH** — any server you can reach over SSH: a NAS, a VPS, a rented storage
box. The app logs in with a key pair it creates for itself, so there is no
password to store and the private key never leaves your machine.

**WebDAV** — Nextcloud, and anything else that speaks it. Give it the address
of your Nextcloud and an app password, and it works out the rest.

Choose under **How to connect**. Both do the same job: both directions, newest
wins, new files copied by themselves, include and exclude rules, test runs, and
the folder-by-folder review before anything is deleted.

### Before choosing WebDAV

Check whether the Nextcloud folder is **external storage** rather than storage
of Nextcloud's own. If it is, it is a view onto something else — often reached
over SFTP — and syncing it over WebDAV puts Nextcloud in the middle of a path
you can take directly. It is slower, and the extra layer brings failures of its
own. Point the app at that storage instead, which for SFTP is the SSH option.

WebDAV is the right choice when the files really are Nextcloud's own.

If the sync is refused with `403 Forbidden` while Nextcloud's own apps keep
working, a web application firewall may be in the way - see **Advanced setup**
at the end.

## Running it

Start a sync from a dashboard button, from an automation, or by running the
script yourself in a terminal — the result shows up in Home Assistant either
way.

Pairs with the [Media Sync integration](https://github.com/mkerstner/media-sync-integration),
which adds buttons, status and the deletion confirmation to Home Assistant.

Everything travels encrypted whichever you pick: SSH, or HTTPS for WebDAV.

Setup and settings are on the **Documentation** tab.

## Advanced setup

### Behind a web application firewall

If Nextcloud sits behind ModSecurity with the OWASP Core Rule Set, the sync
fails with a bare `403 Forbidden` while Nextcloud's own apps keep working, and
Nextcloud's log shows nothing. rclone asks for each folder listing, and sets
the date of a file, with a small XML body but no `Content-Type` header, which
the Core Rule Set refuses - in version 4.30 with rule 920340. This exclusion
lifts that one check for exactly those requests, and has the body read as XML so
it is still inspected:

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
  it an id that is free on your server.
- Check the firewall's log for the id it names. Other versions of the Core
  Rule Set may use a different rule for the same check, such as 920341.
- Only folder listings and date changes, and only rclone's, are affected. Every
  other request is checked as before, and requests that do send a
  `Content-Type` never match.
- **Added this rule before 2.9.3?** It covered listings only. Replace its first
  line, `SecRule REQUEST_METHOD ...`, with the one above.

The documentation shows how to confirm that the firewall is the cause.
