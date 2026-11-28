# nifort. — Native federated messenger

nifort. is a native messenger project for iPhone and Windows. It is not a web chat.

- **iOS:** SwiftUI application.
- **Windows:** native WPF application.
- **Node software:** open-source Node.js + SQLite service that can run on a computer or server controlled by a community operator.
- **No paid messaging provider:** no SMS, Twilio, Firebase, Supabase or mandatory commercial API.

## Product direction

The target experience is a familiar messenger: username/password registration, global people search, direct chats, groups, public channels, voice notes, media and a polished native interface.

## Current development status

This repository is under active architectural migration. The current commits:
- replace SMS/phone onboarding in both native clients with username + password;
- add local group and channel API foundations;
- add signed peer discovery and federated user search;
- add a first text-message relay between explicitly configured peer nodes;
- keep local SQLite storage on each node.

Important limitations of this development snapshot:
- peer nodes must be configured by their operators; there is not yet a public global directory or automatic peer discovery;
- all participating nodes must currently share the same federation secret;
- federated direct messages currently support text only; voice notes and file transfer between nodes are not yet implemented;
- groups and channels are currently local to one node; cross-node group/channel federation is not yet implemented;
- iOS background delivery and push notifications are not implemented;
- a node must be reachable over the network to serve its users. Running a node on a home PC costs no hosting fee, but it is reachable only while that PC is online and network-accessible.

This is not yet a Telegram-equivalent production release. Do not expose a node to the public internet until federation authentication, abuse controls, TLS, backups and rate limits have been reviewed.

## Run one node locally

Requirements: Node.js 20+.

PowerShell:

```powershell
npm install
$env:JWT_SECRET = [guid]::NewGuid().ToString() + [guid]::NewGuid().ToString()
$env:NODE_ENV = "development"
npm start
```

The node listens on port 3000. In the iPhone app, enter the node URL on the sign-in screen. For Windows, set the `NIFORT_NODE_URL` environment variable before launching the app. If the node runs on another PC in your home network, use that PC's LAN IP and port 3000; `127.0.0.1` refers to the same device only.

## Configure a federated node

Copy `.env.example` to `.env` and set:

- `JWT_SECRET`: a unique random secret for this node's account tokens.
- `NIFORT_NODE_URL`: this node's public HTTPS base URL.
- `NIFORT_FEDERATION_SECRET`: a long random federation secret shared only with trusted peer operators.
- `NIFORT_PEERS`: comma-separated HTTPS base URLs of trusted peer nodes.
- `DATA_DIR`: persistent directory for SQLite, node identity and media.

Every peer must list the other peer in `NIFORT_PEERS` and use the same federation secret. Each node creates a persistent `node.id` in its data directory. Back up the entire data directory.

A peer network is not a free hosted service: operators contribute their own always-on machines, connectivity and storage. No single commercial provider is required, but availability depends on the participating nodes.

## Windows app

Install the .NET 8 SDK:

```powershell
dotnet build windows/Nifort/Nifort.csproj -c Release
$env:NIFORT_NODE_URL = "http://127.0.0.1:3000"
dotnet run --project windows/Nifort/Nifort.csproj
```

## iPhone app

Install Xcode on a Mac and XcodeGen:

```bash
brew install xcodegen
cd ios
xcodegen generate
open Nifort.xcodeproj
```

Select your iPhone, set your Apple Developer signing team, then build and install. The GitHub Actions workflow is intended to compile both native clients; check its latest run before relying on a build artifact.

## Docker (self-hosting only)

```powershell
Copy-Item .env.example .env
docker compose up -d --build
```

Docker is optional and is only a packaging method. It does not rent or provide a server. Keep `DATA_DIR` on persistent storage and back it up.
