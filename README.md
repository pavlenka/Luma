<p align="center"><img src="docs/icon.png" width="148" alt="Luma"></p>
<h1 align="center">Luma</h1>
<p align="center">Your photos, in your folders. A native SwiftUI browser for Mac.</p>
<p align="center"><a href="https://apps.prasoft.es/descargas/luma/"><b>Download Luma for Mac ↓</b></a> · <a href="README.es.md">Español</a> · <a href="CHANGELOG.md">What's new</a></p>

![Core tests](https://github.com/pavlenka/Luma/actions/workflows/tests.yml/badge.svg)
![macOS](https://img.shields.io/badge/macOS-14%2B-524aac)
![License](https://img.shields.io/badge/license-MIT-126755)

![Grid selection with synthetic photos](docs/grid.png)

Browse your existing folders. Switch views with **G**, go full screen with **F** and compare camera settings. Filter supported RAW files, select ranges and import images from SD cards into dated folders with duplicate detection. The interface is in Spanish.

![Camera metadata](docs/viewer.png)

### Install
Apple silicon, macOS 14 or later. [Download the DMG and read the guide](https://apps.prasoft.es/descargas/luma/). Check its SHA-256 against the [release](https://github.com/pavlenka/Luma/releases), then drag Luma into Applications. This build is ad hoc signed and **not notarized**. macOS may block it. Read [Apple’s guidance](https://support.apple.com/102445).

### Data and updates
Catalog and thumbnails stay local. Moving files to Trash affects originals, including synced folders. Optional daily checks contact praSoft over HTTPS. Luma verifies the signed manifest and download digest before offering a manual replacement. No photos are sent to the update server.

### Build
Install Xcode and select its developer tools. From a clean checkout run:
```sh
swift test
mkdir -p /tmp/luma-dist
bash Scripts/dmg.sh /tmp/luma-dist
```
For Xcode use the FotosDeCarpetas scheme. Regenerate the project with Python 3 and Scripts/generate_project.py after adding source files. Forks must replace the feed and public key before distributing.

[Technical notes](docs/Technical.md) · [Roadmap](ROADMAP.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT](LICENSE)

Created by Pablo Romero Álvarez · [praSoft](https://prasoft.es/) · [Privacy and legal notice](https://prasoft.es/aviso-legal/#luma)
