# TT Safari

The Safari extension for iOS. Every page reports when it's visible or hidden,
its URL and title changes, and a beat every 15 s while visible, posting each
record straight to the relay (`/tt/safari`). Anything that fails goes to the
background script, which keeps it in `storage.local` and retries. The page
does the sending because iOS Safari suspends extension background scripts
aggressively. The relay works out which page was on
screen and clips it to the times the phone had Safari in front.

It ships inside the iOS app (`ios/project.yml`; built by
`.github/workflows/ios-app.yml`). After installing the app, turn it on in
Settings → Apps → Safari → Extensions → TT Safari (All Websites: Allow). That's
all: the relay and key are baked into the build (`TT_RELAY_URL`, see
`ios/README.md`) and the background script gets them from the native handler
(`sendNativeMessage` `{type: "settings"}`). No device name is needed either; the
relay files unnamed Safari records under the phone. The popup shows where it
sends and can override the relay.

Files here are copied flat into the extension bundle; this README is excluded.
