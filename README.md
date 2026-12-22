# NodeMotionText

A small iOS runtime text-logging and translation-injection dylib for Node Motion.

## Why this exists

At the time of Node Motion's release, an English-language IPA was not available. This project is intended for people who want to investigate the app's Chinese UI text and try patching it into English themselves.

It is a community translation aid, not an official English release, and it does not include a complete English translation. Anyone working on an English patch can use the text dump as a starting point and contribute or prepare a `translations.tsv` dictionary.

## What it does

NodeMotionText hooks a Godot text-rendering function inside the running Node Motion process. When the app submits text for shaping and drawing, the hook:

1. Checks the string and identifies text containing CJK characters.
2. Writes each unique matching string to `nodemotion_strings.txt` in the app's Documents directory.
3. If a translation dictionary is present, replaces matching Chinese text with the supplied English text before passing it back to Godot.
4. Leaves strings without a matching translation unchanged.

The hook is installed by locating the Node Motion image and replacing references to the target Godot function in its data/function tables. It checks the target function's expected prologue before patching. If the binary does not match, it records a failure rather than assuming the offset is valid.

When Node Motion moves to the background, the dylib also attempts to copy the current text log to the iOS clipboard.

## Translation dictionary

Create a UTF-8 text file named `translations.tsv` in the app's Documents directory. Add one entry per line:

```tsv
# Chinese<TAB>English
导出视频	Export Video
设置	Settings
```

The separator must be a literal tab character. Lines beginning with `#` and empty lines are ignored.

Matching is performed in two ways:

- **Exact match:** if the complete displayed string exists in the dictionary, it is replaced with the corresponding English string.
- **Substring match:** otherwise, dictionary entries are applied as replacements within the displayed string. Longer Chinese keys are processed first.

This allows a short entry such as `项<TAB>items` to translate a larger label containing that term. However, broad substring entries can produce awkward or incorrect wording, so prefer complete-string translations where possible and review the results in the app.

The dictionary is loaded when the dylib initializes. Restart Node Motion after changing the file so it is reloaded.

## Log output

The dylib writes:

- `nodemotion_strings.txt`: unique CJK-containing strings observed by the hook, with one string per line.
- `translations.tsv`: optional user-maintained translation dictionary. The dylib reads this file; it does not generate it.

Both files are stored in the app's iOS Documents directory. When using LiveContainer, this is the Documents directory associated with the Node Motion app/container. The log is appended to across launches, with a session marker added at startup.

The log is useful for collecting text that appears only after opening particular screens, menus, dialogs, or tools. Browse the app and exercise its UI to collect more strings.

## Examples

A ready-to-use English translation dictionary and installation guide are available in [`examples/`](examples/README.md). Copy `examples/translations.tsv` into the Node Motion app's Documents directory as described in that guide.

## Building

This repository includes a GitHub Actions workflow at `.github/workflows/build.yml`.

1. Open the repository's **Actions** tab.
2. Select **Build dylib**.
3. Run the workflow with **Run workflow**.
4. Open the completed workflow run.
5. Download the `NodeMotionText` artifact.

The workflow compiles `NodeMotionText.mm` for iOS arm64 using the iPhoneOS SDK, with an iOS 14.0 deployment target. It then applies ad-hoc code signing and uploads the dylib as a workflow artifact. It does not create a GitHub Release.

You can also build from a Mac with Xcode command-line tools installed:

```sh
SDK=$(xcrun --sdk iphoneos --show-sdk-path)

xcrun clang++ -arch arm64 -isysroot "$SDK" -miphoneos-version-min=14.0 \
  -std=c++17 -fobjc-arc -O2 -dynamiclib \
  -framework Foundation -framework UIKit \
  -install_name @rpath/NodeMotionText.dylib \
  -o NodeMotionText.dylib NodeMotionText.mm

codesign -f -s - NodeMotionText.dylib
```

## Compatibility and limitations

- The current hook targets the Node Motion iOS binary identified in the source as **com.shallwaystudio, version 1.0.6**, built with a custom **Godot 4.7.1** build.
- The compiled library targets **arm64** and has an iOS 14.0 minimum deployment target.
- The function offset, expected machine-code prologue, Godot string layout, and image name are build-specific. A different Node Motion version or binary can fail the validation check or be incompatible. Do not assume an update is supported until the hook has been revalidated.
- This is a runtime text hook, not a full localization system. It does not translate images, text baked into textures, or content that does not pass through the hooked Godot function.
- Translation quality depends entirely on the dictionary supplied by the user. Context, pluralization, layout width, and font coverage may require manual review.
- The hook uses internal app implementation details and can be affected by app updates, operating-system changes, or injection/container behavior.
- The current source logs CJK-containing strings; it is not a general-purpose dump of every string in the app.

If the app crashes, text becomes corrupted, or the hook reports a version/prologue mismatch, remove the injected dylib and retry with an unmodified app copy. Keep backups of the app and translation files.

## Project status

This is an experimental community tool for collecting and applying text replacements. It is provided as-is. A complete, verified English translation and compatibility with future Node Motion releases are not guaranteed.

## Disclaimer

NodeMotionText is an independent, unofficial project and is not affiliated with, endorsed by, or supported by the Node Motion developers. Node Motion and related names belong to their respective owners. Use the tool only with app copies and devices you are authorized to modify, and comply with the app's applicable terms and local laws.
