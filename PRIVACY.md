# Appwright privacy policy

Effective 10 December 2026.

Appwright is an iPhone app that builds SwiftUI apps on the device, with an optional AI agent. This page says what leaves your iPhone, where it goes and what stays.

## Summary

- No account, no analytics, no tracking, no advertising. Appwright contains no analytics or crash-reporting service, and it makes no requests to Blackpaw Studio servers.
- Your projects, chats and settings stay on your iPhone.
- Your API keys stay in the iPhone's Keychain and are sent only to the provider you chose.
- If you use the agent, your prompts and project code go to that provider.

## What stays on your iPhone

Projects, build output, agent chat history, the apps you build, and settings are stored in the app's own storage on the device. Projects and exports show up in the Files app because you can open them there. Nothing is synced to a Blackpaw Studio server, because there isn't one.

The signing certificate you import and its password are stored in the Keychain. They are used only to sign the apps you build.


## Getting the iOS SDK from Apple

On first run Appwright downloads parts of Apple's iOS SDK. This is the only time it asks for your Apple ID.

- You sign in on Apple's own page, in a web view with a temporary data store that is discarded afterwards. Appwright never sees your Apple ID or password.
- Appwright reads one cookie from that web view, Apple's download-session cookie. It is held in memory only, never written to disk, the Keychain or logs, and it is gone when the app quits.
- The cookie is sent only to `download.developer.apple.com`. Downloads follow redirects only to `apple.com`, and never forward the cookie to any other host.
- The list of files to fetch ships inside the app. Appwright doesn't download it from a server.

If you import the SDK from a Mac instead, nothing is downloaded.

## Permissions the apps you build can use

Apps you build run inside Appwright, so iOS shows its permission prompts, such as camera, microphone, photos, location, contacts, calendars and Bluetooth, under Appwright's name. Each prompt appears only when an app you built asks for it, and you decide. The list is in [docs/release/entitlements.md](docs/release/entitlements.md).

## Notifications and Live Activities

Appwright uses local notifications and a Live Activity to tell you about agent progress and build results. They are generated on the device. There are no push notifications and no push server.

## Installing and updating

You install Appwright through SideStore or AltStore Classic, which fetch `https://apps.blackpaw.studio/source.json` and the app file from that site. The site is a static web host and may keep standard server logs (IP address, time, requested file). Appwright itself doesn't contact it. SideStore, AltStore and Apple have their own privacy policies for the signing and install steps.

## Sharing

Features like Share All Runs, Share Source and Export IPA create a file and open the iOS share sheet. Nothing leaves your iPhone unless you choose a destination.

## Children

Appwright isn't directed at children, and it collects no personal information from anyone.