# Install OpenDive

Use macOS 14 or later. The beta targets Apple Silicon. For a source build, install Xcode 16 or newer, select its command line tools, and run from the extracted source folder.

```sh
swift test
scripts/build.sh
open build/OpenDive.app
```

If a DMG is offered, verify the downloaded files against SHA256SUMS.txt with `shasum -a 256` and drag OpenDive to Applications. A filename marked unnotarized identifies a developer build. macOS may block it. Build from source instead of disabling security protections.

1. Create your own [Gemini API key](https://aistudio.google.com/apikey) with Live access. Check your account billing before use.
2. Choose **OpenDive → Gemini API Key…**, paste it and save. Use Remove to delete it from Keychain. Environment keys override Keychain. Local .env files are a fallback.
3. Allow Accessibility and Screen Recording in System Settings → Privacy & Security. Relaunch when requested. Allow Microphone for voice.
4. Close sensitive windows. Try a harmless request in an empty TextEdit document. Check the result and press Escape twice to stop.

See [privacy](privacy.md) and [troubleshooting](troubleshooting.md).
