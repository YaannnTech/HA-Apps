# Chhoto URL for Home Assistant

![Chhoto URL web UI with a list of short links](https://raw.githubusercontent.com/YaannnTech/HA-Apps/main/.github/images/chhoto-url-web-ui.png)

[Chhoto URL](https://github.com/SinTan1729/chhoto-url) by SinTan1729 is a simple, fast, self-hosted URL shortener written in Rust, with no unnecessary features.

This app runs it inside Home Assistant. It is a thin wrapper around the official `sintan1729/chhoto-url` Docker image.

## Highlights

- Create short links with your own name or a random one.
- See hits per link, set an expiry time, edit links, and show a QR code for any link.
- Opens from the Home Assistant sidebar, or directly on port `4567`.
- Optional JSON API for scripts and the command line.
- Links and the admin login are kept in the app's storage, so they survive restarts and updates.

## Requirements

- Home Assistant on `amd64` or `aarch64`.
- For short links that work outside your home: A public URL that forwards to port `4567` (set it as **Public Site URL**).

## Installation

1. If not already done in HA, add this repository (`https://github.com/YaannnTech/HA-Apps`) to **Settings → Apps → Install Apps → ⋮ → Repositories → Add**, or simply press this button: <br>
[![Add Repository](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2FYaannnTech%2FHA-Apps)
2. Install **Chhoto URL**.
3. (Optional) Set an **Admin Password** on the Configuration tab.
4. Start the app, then open it from the **Chhoto URL** entry in the sidebar, or at `http://HOME_ASSISTANT_IP:4567/`.

## Settings

All settings are on the app's **Configuration** tab:

| Setting | What it does |
| --- | --- |
| **Admin Password** | Optional. Password used to add, list, or delete short links. Leave it blank to allow open access to everyone. |
| **Public Site URL** | Optional. Base URL used for the short links, e.g. `https://s.example.com`. Defaults to Home Assistant's host (from its internal URL, else the host IP) plus this app's port, e.g. `http://homeassistant.local:4567`. |
| **API Key** | Optional. Enables Chhoto URL's JSON API and CLI usage. |
| **Allow public link creation** | Lets anyone create short links without the admin password. |
| **Enable WAL database mode** | Recommended for better performance; the database already lives in the app's persistent storage. |
| **Redirect Method** | `Permanent` (308, default) or `Temporary` (307). |
| **Recover database** | Only for a damaged database, see [Database check](#database-check). Off by default, turns itself off after use. |

Optional settings without a value are hidden; enable **Show unused optional configuration options** on the Configuration tab to see them.

## Database check

The app checks the link database before starting. If the check finds damage, the app stops and shows a Home Assistant notification. There are two ways to fix it:

- **With a Home Assistant backup from before the damage:** Restore only the Chhoto URL app from **Settings > System > Backups**.
- **Without one:** Turn on **Recover database** on the Configuration tab, save and start the app. It restores the newest usable copy from its own storage.
  Links created or changed after that copy are lost. If there is no usable copy, the app reads the links it can from the damaged database, and some may be missing.

A notification shows what was restored. The damaged database is kept in the app's storage as `urls.sqlite.damaged-<date>`. Once the database passes the check, the damage notification disappears.

## Related links

- [Chhoto URL upstream repository](https://github.com/SinTan1729/chhoto-url)
