# Deploy the nifort API on Bothost

This project uses one central API instance for the public iPhone and Windows clients. Users do not enter a node URL in the app. The API address is compiled into the iPhone app as `NIFORT_API_BASE_URL`.

## 1. Create the API service

1. In Bothost, create a new application from the GitHub repository `MillerWhite/my-chat`, branch `main`.
2. Select the repository's Dockerfile for the build. The Node application runs from `/usr/src/app` so a platform bind mount over `/app` cannot hide the installed dependencies.
3. Use a persistent volume mounted at `/app/data`. The SQLite database, node identity and uploaded media are stored there.
4. Expose the application port `3000` (or use the port assigned by the platform).

## 2. Set environment variables

Set these in the Bothost environment settings. Do not commit real secrets to GitHub.

| Variable | Value |
|---|---|
| `NODE_ENV` | `production` |
| `HOST` | `0.0.0.0` |
| `PORT` | `3000` unless Bothost injects its own port |
| `DATA_DIR` | `/app/data` |
| `JWT_SECRET` | A randomly generated secret with at least 32 characters |
| `NIFORT_NODE_URL` | Optional; only needed when federation is enabled |

`NIFORT_FEDERATION_SECRET` and `NIFORT_PEERS` are only needed if separate trusted nodes are added later. A single central service does not need federation configured.

## 3. Verify the service

After deployment, open:

`https://YOUR-BOTHOST-DOMAIN/health`

A healthy service responds with JSON similar to:

```json
{"ok":true,"service":"nifort-api"}
```

Keep the assigned HTTPS domain. It is an internal app setting, not a field shown to users. The single-node registration and messaging API works without federation variables.

## 4. Connect the iPhone build

In Codemagic, add the environment variable `NIFORT_API_BASE_URL` with the exact HTTPS service URL (no trailing slash is fine). The workflow passes it into XcodeGen/Xcode build settings and stores it in the app's Info.plist.

Then run the `nifort-iphone-ipa` workflow again. The app will use the configured API automatically; users will only see username/password registration.

## Important

- Do not use an ephemeral filesystem for the SQLite database. The persistent volume at `/app/data` is required or user accounts and messages can be lost when the service is recreated.
- Back up the `/app/data` volume.
- Keep `JWT_SECRET` private and stable. Rotating it invalidates existing login tokens.
- This is a single central service for the current release. Federation is an optional later capability, not a user-facing setup step.
