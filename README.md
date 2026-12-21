# Xcode Projects

Three standalone SwiftUI projects for iOS. Each folder contains its own Xcode project; there is no shared workspace.

| Project | What it does |
| --- | --- |
| [Droneaware](Droneaware/) | Maps drone Remote ID data supplied by Droneaware's public service. |
| [Homelab](Homelab/) | Displays server drive status and temperature, with optional Govee controls. Configure your own endpoint and key in the app. |
| [Notes](Notes/) | A notes client with local storage and a queue for offline edits. Replace the example backend URL in your local copy before trying sync. |

Open the corresponding `.xcodeproj` in Xcode, choose its app scheme, and select an iOS simulator. Running on a physical device requires your own signing setup and compatible device. Network features depend on your configuration and on the external services; don't commit live addresses or credentials.

This repository contains project snapshots, not the original Git history.

All three Debug schemes compiled for the iOS Simulator. App launch, physical hardware, and live services were not tested.

## Prototypes

- [Vehicle dashboard concept](Prototypes/) (documentation only).
