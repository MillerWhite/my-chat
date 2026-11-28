# nifort Messenger

Private, self-hostable real-time messenger. Dark responsive interface, account registration/login, private one-to-one chats, persistent SQLite messages, voice notes and live updates.

## Run on your PC (Windows 10/11)

1. Install Node.js 20 LTS from https://nodejs.org/.
2. Download this repository or clone it: `git clone https://github.com/MillerWhite/my-chat.git`.
3. Open PowerShell in the project folder and run `npm install`.
4. Set a private JWT secret: `$env:JWT_SECRET = [guid]::NewGuid().ToString() + [guid]::NewGuid().ToString()`.
5. Start: `npm start`.
6. On the PC open `http://localhost:3000`.
7. On your iPhone, connected to the same Wi-Fi, open `http://PC-LAN-IP:3000` (find the IPv4 address with `ipconfig`). Allow microphone access for voice messages. For iPhone microphone access, browsers generally require HTTPS or localhost; use the hosted HTTPS deployment for reliable voice recording.

## Deploy

The app listens on `0.0.0.0` and uses `PORT`. Set `JWT_SECRET` to a random 32+ character secret and set `DATA_DIR` to persistent storage. The `.data` directory contains the SQLite database and uploaded audio; back it up. Do not deploy on an ephemeral filesystem if you need messages and voice notes to survive restarts.

## API

- `POST /api/register` — create account (`username`, `displayName`, `password`)
- `POST /api/login` — authenticate
- `GET /api/me` — current account
- `GET /api/users/search?q=...` — find users
- `POST /api/conversations` — create or reuse a direct conversation
- `GET /api/conversations` — conversation list
- `GET /api/conversations/:id/messages` — message history
- `POST /api/upload` — upload audio/image (12 MB max)

## Important

This is an initial functional beta, not a production security audit. It does not yet include end-to-end encryption, password reset, push notifications, group chats, or abuse reporting. Run behind HTTPS in public deployments. Free hosting tiers may sleep, cap storage/bandwidth, or delete ephemeral data; truly unlimited free cloud messaging cannot be guaranteed. Self-hosting on your PC keeps the service under your control, but it is available to other devices only while the PC and server are running.
