# MudEdit relay

Opens a Markdown file that lives on another machine from an ordinary link:

    https://relay.example.com/o#studio/p690Fd8IKWOJhNb7VR3asQ/notes.md

The file stays where it is. MudEdit shows a copy, sends your changes back, and
follows those made there. Neither machine needs an open port or a VPN; both only
connect out to a small server of yours.

One program, `mudedit-relay`, does all the parts. It needs Go to build and
nothing to run:

    go build && go test

## Setting up

On the first machine:

    mudedit-relay setup https://relay.example.com
    mudedit-relay install

`setup` prints the `-token-hash` the server needs. On the server, put it in
`.env` as `MUDEDIT_RELAY_TOKEN_HASH`, start `docker compose up -d --build`, and
have an HTTPS proxy pass the site on to it.

On each other machine, `mudedit-relay join`, then `install` if it has files to
share. `join` asks for the code that `mudedit-relay code` prints on the first.
MudEdit reads the same settings, in `~/.config/mudedit`.

## Sharing

    mudedit-relay share notes.md      # prints the link
    mudedit-relay shares              # what this machine shares
    mudedit-relay unshare notes.md    # ends it

To have a coding agent hand out links, tell it to run `share` on the Markdown
files it presents and to show what that prints.

## Opening links without the browser

The link's page hands over to MudEdit, which the browser asks you to confirm.
Let it always do so, then tick the box on the page, and the tab closes by itself
from the next link on.

macOS can skip the page for links clicked in other apps, if the app is signed
for your domain:

- On the server, set `MUDEDIT_RELAY_APP_ID` to `TEAMID.bundle.id`.
- Sign the app with the entitlement `com.apple.developer.associated-domains`
  set to `applinks:relay.example.com`, and a provisioning profile that allows
  it. This needs a paid Apple developer account.

Apple reads the server's declaration through its own cache, so a change there
can take an hour or more to count.

## What protects the files

- Only shared files can be read or written, plus, to be read, the images in the
  folder of a shared file and below. Everything else gets one same refusal.
- A link is not enough to open a file. It takes the group's secret, which only
  the machines that joined have.
- Everything between machines is encrypted with keys derived from that secret
  (AES-256-GCM). The server has a hash that lets it recognize the machines; it
  can't read or forge a message, and an old one played again is refused. It does
  see when machines talk, their addresses, and how much they send.
- What a link names comes after the `#`, which browsers don't send.

Whoever gets the secret, or the use of one of the machines, can reach all shared
files. If that happens, `setup -force` on one machine makes a new secret; the
others then join again, and the server gets the new hash.
