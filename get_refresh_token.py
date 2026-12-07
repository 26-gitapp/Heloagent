#!/usr/bin/env python3
"""One-time helper: get a YouTube upload refresh token for the user's own
Google account. Run locally in a browser (once), then store the printed
refresh token as the YT_REFRESH_TOKEN repo secret.

Needs: a Google Cloud project with YouTube Data API v3 enabled and an
OAuth 2.0 "Desktop app" client (client ID + secret). Paste them below
when prompted; nothing is written to disk except the printed token,
which you copy into the repo secret yourself.
"""

import json

from google_auth_oauthlib.flow import InstalledAppFlow

SCOPES = ["https://www.googleapis.com/auth/youtube.upload"]


def main():
    client_id = input("YT_CLIENT_ID: ").strip()
    client_secret = input("YT_CLIENT_SECRET: ").strip()
    config = {
        "installed": {
            "client_id": client_id,
            "client_secret": client_secret,
            "auth_uri": "https://accounts.google.com/o/oauth2/auth",
            "token_uri": "https://oauth2.googleapis.com/token",
            "redirect_uris": ["http://localhost"],
        }
    }
    flow = InstalledAppFlow.from_client_config(config, SCOPES)
    creds = flow.run_local_server(port=0)
    print("\nCopy this value into the YT_REFRESH_TOKEN repo secret:")
    print(creds.refresh_token)


if __name__ == "__main__":
    main()
