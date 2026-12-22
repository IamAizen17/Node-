# English translation example

This folder contains a ready-to-use English translation dictionary for Node Motion.

## Install

1. Build or obtain `NodeMotionText.dylib` and inject it into the Node Motion app as described in the repository's main README.
2. Open Node Motion once so the app's Documents directory is created.
3. In the Node Motion container's **Documents** directory, copy `translations.tsv` from this folder.
4. Confirm the destination filename is exactly `translations.tsv`, not `translation.tsv`.
5. Fully close Node Motion and launch it again. The dictionary is loaded once when the dylib initializes.

When using LiveContainer, use the Documents directory belonging to the Node Motion app/container, not LiveContainer's own unrelated Documents folder. The dictionary does not belong inside the app bundle or beside the dylib unless that location is also the app's Documents directory.

Expected layout:

```text
Node Motion Documents/
├── translations.tsv
└── nodemotion_strings.txt
```

## File format

The dictionary is UTF-8, tab-separated text. Each non-comment row has the source string, one literal tab character, then its English replacement:

```tsv
设置<TAB>Settings
导出视频<TAB>Export Video
```

The `<TAB>` notation above is explanatory only. In the actual file, use a real tab character. Keep the Chinese source text exactly as it appears in `nodemotion_strings.txt`, including any invisible characters. Do not add extra tabs to a row.

Blank lines and lines beginning with `#` are ignored. Rows without a tab, rows with an empty source, and rows with an empty English replacement are skipped. The supplied dictionary contains translations collected from the provided Node Motion string log; it is a community translation aid, not an official or guaranteed complete localization.

## How translation works

At startup, NodeMotionText reads `Documents/translations.tsv` into memory. For each CJK-containing string submitted to the hooked Godot text renderer:

1. It first checks for a complete-string match. An exact match replaces the entire displayed string.
2. If there is no exact match, it applies dictionary entries as substring replacements. Longer source strings are processed before shorter ones.
3. If no entry matches, the original text is passed through unchanged.

The dictionary is loaded at dylib initialization, so restart Node Motion after editing it. Changes made while the app is already running are not picked up automatically.

## Editing and troubleshooting

- Use a UTF-8 capable text editor and preserve the tab separators.
- Prefer full-string entries when possible. Short substring entries can change unrelated labels or produce awkward grammar.
- If a label remains Chinese, check whether its exact source text appears in `nodemotion_strings.txt`. Preserve trailing zero-width characters and other whitespace exactly.
- If the app behaves unexpectedly, remove or rename `translations.tsv` and relaunch. With no dictionary present, the dylib runs in log-only mode.
- This hook only sees text that passes through the hooked Godot renderer. Text baked into images or rendered through another path is not translated.
