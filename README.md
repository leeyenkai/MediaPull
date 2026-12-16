<p align="center">
  <img src="docs/images/icon.png" width="128" alt="MediaPull icon">
</p>

<h1 align="center">MediaPull</h1>

<p align="center">Collect images, videos and audio from the web, bring them in from phones, cameras and drives, and keep them in order.<br>A Mac app that never uploads anything.</p>

![Collect: browse a page and every image on it appears, at its largest size](docs/images/collect.jpg)

## What it does

- **Collect** every image and video on a page as you browse, at its largest size. Save with ⌘S.
- **Download** from Instagram, YouTube, Bluesky, Pinterest and hundreds of other sites, with Update for accounts you follow.
- **Organise** any folder by date, event, subject, person or place, find duplicates, and undo any change with ⌘Z.
- **Search** your photos by what they show, the text in them, places and people. Everything runs on your Mac.
- **Edit and frame** photos, videos and audio. Your originals are never changed: Export writes a new file.
- **Import** from iPhones, Android phones, cameras and drives, copying only what is new.

| Organise | Downloads |
|---|---|
| ![Organise: a folder of photos about to be sorted by what they show](docs/images/organise.jpg) | ![Downloads: choose a video's format and resolution, then Download or Save As](docs/images/downloads.jpg) |
| **Profile view** | **Devices** |
| ![Profile view: a saved account with its highlights, pinned post and Reels](docs/images/profile.jpg) | ![Devices: a phone's photos and clips, with Import 4 New](docs/images/devices.jpg) |

![Edit/Frame: a photo in the Poster template, its title selected on the canvas with its text settings beside it](docs/images/edit-frame.jpg)

The screenshots show NASA images, which are in the public domain, NASA's Image of the Day page, and a Blender open movie.

## Install

Download the `.dmg` from [Releases](https://github.com/leeyenkai/MediaPull/releases), open it and drag MediaPull to Applications. Needs macOS 26 or later on Apple silicon. The app is not notarized: the first time, right-click MediaPull and choose Open.

## Build

```bash
./scripts/install-app.sh
```

Needs Xcode 27. Tests: `./scripts/check.sh`. Disk image: `./scripts/make-dmg.sh`. Specification: [docs/SPEC.md](docs/SPEC.md).

## Licences

Bundled: gallery-dl (GPL-2.0), yt-dlp (Unlicense), Python (PSF), ffmpeg (LGPL-2.1), GeoNames (CC BY 4.0) and the analysis models in [docs/spikes/analysis-models.md](docs/spikes/analysis-models.md), some for non-commercial or research use only.
