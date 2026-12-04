# ReTube

A native SwiftUI YouTube client for iOS 17+, built to run in LiveContainer.

## Features

- **No ads.** Streams are played directly, so YouTube's ads are never loaded.
- **Background play and picture-in-picture**, with lock-screen and Control Centre controls.
- **SponsorBlock.** Sponsor, self-promo and other segments are skipped automatically, and you can choose which categories.
- **Quality and speed.** Separate defaults for Wi-Fi and mobile data (up to 4K over HLS), and 0.25×–4× speed.
- **Downloads.** Video up to 1080p or audio only, saved to Files or Photos.
- **Subscriptions without logging in.** Import from Google Takeout, NewPipe, FreeTube or OPML. The feed is built from each channel's public RSS feed.
- **Optional Google sign-in.** OAuth with your own client ID imports your real subscriptions, likes videos and syncs subscribe and unsubscribe.
- Return YouTube Dislike counts, hiding Shorts, resume position, autoplay, Watch Later, history, a pure-black theme, and backup and restore.
- Paste any YouTube link into Search to play it. `retube://watch?v=ID` links work too.

## Install

Every push to `main` builds an unsigned IPA. It's published on the [Releases](../../releases) page, and the newest one is marked Latest. Install it in LiveContainer.

## When playback breaks

YouTube changes its internal API from time to time. The client names and versions are at the top of `ReTube/Services/InnerTube.swift`, and they're usually the only thing that needs updating. The player's error box shows which client failed and why.

## Build

`brew install xcodegen && xcodegen generate`, then open `ReTube.xcodeproj`. CI does the same thing in `.github/workflows/build.yml`.
