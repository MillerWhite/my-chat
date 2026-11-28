# nifort. — Native Messenger

Nifort is being rebuilt as two standalone clients with one shared internet backend:
- **iOS:** SwiftUI application (no browser wrapper).
- **Windows:** native WPF desktop application.
- **Backend:** Node.js API, SQLite persistence, authenticated sessions and messaging.

The old browser UI is no longer served. Both native clients connect to the same HTTPS API.

## Backend (development)

Requirements: Node.js 20+.

```powershell
npm install
$env:JWT_SECRET = [guid]::NewGuid().ToString() + [guid]::NewGuid().ToString()
$env:NODE_ENV = "development"
npm start
```

The development server listens on port 3000. OTP codes are printed to the server console and returned as a development-only debug field. Never run with `NODE_ENV=development` on a public server.

## Phone registration

Phone numbers use international E.164 format. In development, the one-time code is logged locally. In production, configure Twilio credentials:
- `TWILIO_ACCOUNT_SID`
- `TWILIO_AUTH_TOKEN`
- `TWILIO_FROM_NUMBER`

Set `NODE_ENV=production` and a random `JWT_SECRET` of at least 32 characters. Production mode deliberately refuses to expose OTP codes when SMS credentials are missing. SMS delivery is provided by an external carrier and may incur charges.

## Windows app

Install the .NET 8 SDK. Set the API URL in `windows/Nifort/MainWindow.xaml.cs` (constant `Api`) to your deployed HTTPS backend, then run:

```powershell
dotnet build windows/Nifort/Nifort.csproj -c Release
dotnet run --project windows/Nifort/Nifort.csproj
```

## iPhone app

Install Xcode on a Mac. Set the API URL in `ios/Nifort/NifortApp.swift` (constant `base`) to the same deployed HTTPS backend.

```bash
brew install xcodegen
cd ios
xcodegen generate
open Nifort.xcodeproj
```

Select your iPhone, set your Apple Developer signing team in Xcode, then build and install. The CI workflow also compiles the iOS Simulator target.

## Current implementation scope

The native clients currently include phone-code sign-in, account creation, direct conversation list, user lookup, text messaging, message history, voice recording, audio upload and playback. iOS stores the session in Keychain; Windows protects it with DPAPI. Push notifications, groups, end-to-end encryption, image/file attachments UI and read receipts are not yet implemented.

## Deploy the backend on Bothost

Create a separate Node.js service from this repository (select the Node.js runtime, not the custom Dockerfile mode). Set the start command to `npm start`, internal port to `3000`, and persistent data path to `/app/data`. Configure `NODE_ENV=production`, `DATA_DIR=/app/data`, a random `JWT_SECRET` (32+ characters), and the Twilio variables above. Enable the HTTPS domain. After the host provides the API domain, put that exact `https://...` URL into the `base` constant in `ios/Nifort/NifortApp.swift` and the `Api` constant in `windows/Nifort/MainWindow.xaml.cs`, then rebuild both clients.

## Run the backend with Docker

Copy `.env.example` to `.env`, set a long random `JWT_SECRET`, add Twilio credentials for production SMS, then run `docker compose up -d --build`. The SQLite database and uploaded voice notes are stored in the mounted `./data` directory.

## Hosting and availability

The backend must be deployed to a persistent HTTPS host for iPhone and Windows to communicate over the internet at all times. A server running on your PC is reachable only while that PC is powered on and connected. Free hosting plans may sleep, cap traffic/storage, or remove persistent data; unlimited free online hosting cannot be guaranteed. Keep the SQLite database and uploads on persistent storage and back them up.
