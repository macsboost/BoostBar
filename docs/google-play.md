# Sending the Android apps to Google Play

Publishing a release sends its Android app to Google Play: **Publish Release** sends BoostBar and **Publish ClipBridge**
sends ClipBridge, to production at 100%, for Google's review. `.github/workflows/google-play.yml` does it with
`scripts/play_upload.py`. A version Google Play already has is skipped. A version still in review gives way to the newer
one. If Google Play refuses, the GitHub release stays published and nothing changes on Google Play.

Anything else waiting in Play Console under Publishing overview goes for review at the same time.

## For every new Android version

Write what's new, in 500 characters or fewer, in `docs/play/notes/boostbar-<version>.txt` or
`docs/play/notes/clipbridge-<version>.txt`. Pull requests that change a version fail until the file is there.

## By hand

Actions > Google Play > Run workflow sends the newest published release of either app. It starts with "Only check"
ticked: that signs in, looks, and sends nothing. Untick it to send.

## One-time setup

No key or password is stored. Google trusts one thing: this workflow, on this repository's `main` branch.

1. In [Google Cloud Shell](https://shell.cloud.google.com), signed in as the Play Console owner, run
   `scripts/play-setup.sh`. It makes a project, a service account and the trust rule, and prints two lines.
2. Play Console > Users and permissions > Invite new users: the service account's address, and under App permissions both
   apps with *View app information (read-only)* and *Release to production, exclude devices, and use Play App Signing*.
   Nothing under Account permissions.
3. Put the two printed lines in the `env:` block of `google-play.yml`.
4. Run the workflow by hand with "Only check" ticked.

To stop it: remove that user in Play Console.
