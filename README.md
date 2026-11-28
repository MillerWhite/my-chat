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

The node listens on port 3000. The iPhone app does not ask users for a node address. Its central API URL is injected into the build as `NIFORT_API_BASE_URL`. Deploy the API first using [the Bothost deployment guide](docs/BOTHOST_DEPLOY.md), then set the same HTTPS URL in Codemagic before building the IPA. Windows can still use `NIFORT_NODE_URL` as a local operator setting.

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

## iPhone app — Codemagic + Sideloadly

The repository includes `codemagic.yaml`. Connect `MillerWhite/my-chat` to Codemagic, add `NIFORT_API_BASE_URL` as an environment variable containing the deployed API HTTPS URL, and start the `nifort-iphone-ipa` workflow. It generates the Xcode project, compiles the native SwiftUI app and packages an **unsigned IPA** as `Nifort-unsigned.ipa`.

1. In Codemagic, add this GitHub repository as an application.
2. Run the `nifort-iphone-ipa` workflow.
3. When the build succeeds, download `Nifort-unsigned.ipa` from the build's Artifacts section.
4. Open Sideloadly on Windows, connect and unlock the iPhone, drag the IPA into Sideloadly, enter your Apple ID and start sideloading.
5. On iOS 16+, enable Developer Mode if prompted, then trust the developer profile in Settings.

The IPA is intentionally unsigned in Codemagic: Sideloadly signs it with the Apple ID used for installation. A free Apple ID has Apple's sideloading limits: the app signature expires after 7 days and modern iOS allows up to 3 simultaneously sideloaded apps. Sideloadly's refresh feature can renew the app when the computer can reach the iPhone over USB or configured Wi-Fi. See the [official Sideloadly FAQ](https://sideloadly.io/faq).

Official tools: [Codemagic](https://codemagic.io/) · [Sideloadly](https://sideloadly.io/)

## Windows app — standalone EXE

GitHub Actions publishes `Nifort.exe` as the `Nifort-Windows-x64` artifact. It is built self-contained for Windows x64, so the .NET runtime does not need to be installed separately.

1. Open the repository's Actions tab.
2. Select the latest successful `Build Nifort clients` run.
3. Download the `Nifort-Windows-x64` artifact ZIP and extract `Nifort.exe`.
4. Set `NIFORT_NODE_URL` to the address of your Nifort node before starting the app.

To build locally, install the .NET 8 SDK and run:

```powershell
$env:NIFORT_NODE_URL = "http://127.0.0.1:3000"
dotnet publish windows/Nifort/Nifort.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -o artifacts/windows
```

The executable is written to `artifacts/windows/Nifort.exe`.

## Docker (self-hosting only)

```powershell
Copy-Item .env.example .env
docker compose up -d --build
```

Docker is optional and is only a packaging method. It does not rent or provide a server. Keep `DATA_DIR` on persistent storage and back it up.
