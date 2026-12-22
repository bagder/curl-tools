# curl-tools

Tools that help me develop and maintain curl

## `curl.el`

Emacs Lisp mode for editing curl code.

## `deletetag.sh`

Remove a tag both locally and remotely.

## `ghissue.sh`

Submit a GitHub issue from a markdown file, optionally provide a tarball.

## `ghpull.sh`

Pull a pull-request into the current master, pop up rebase -i and if
necessary, outputs a welcome to a newbie to post on Mastodon.

## `ghpush.sh`

Push the current pending commits, check which pull-request it closes and send
a "thanks, merged" message in that pull-request on GitHub.

## `git2email.pl`

A script to run in a cronjob that checks for new new commits and sends email
about them, include a diff of the changes. Used for the [curl-commits mailing
list](https://lists.haxx.se/listinfo/curl-commits).
