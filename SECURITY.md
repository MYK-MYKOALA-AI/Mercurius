# Security

Do not post credentials, transcripts, recordings or exploitable security details in a public issue. Use this repository's private vulnerability reporting feature when available. If it is unavailable, contact MyKoala through [mykoala.com.au](https://mykoala.com.au/) and ask for a private reporting channel before sending sensitive details. There is no promised response deadline.

The Mac download is signed with a Developer ID and notarised by Apple, which scans for known malware. That is not a security certification. Get it only from this repository’s releases. Windows and Linux are source previews with no public installer. Treat microphone, Accessibility, browser automation, local history and API access as sensitive permissions. Grant only what you use.

Mac dictation, retries and optional polish run locally. Existing provider Keychain items stay untouched. Dictation history lasts seven days unless pinned. Failed recordings expire after ten minutes. Secure fields and known password managers are excluded. Never include personal speech or history in a bug report.

Language downloads use Apple services. With separate permission, Google document export uses your current browser and YouTube captions send a video ID to YouTube. Choose **Not now** for an on-screen clip. You can reset these choices under **Settings → Online clips**. See [local dictation and optional online clips](README.md#local-dictation-and-optional-online-clips).

The publication check scans for common credential formats and private files. It cannot prove the absence of every secret. If a real credential is exposed, notify its owner privately and revoke or rotate it with the owner's authorization; deleting a public file does not remove prior copies.
