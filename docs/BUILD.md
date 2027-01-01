# בנייה והתקנה

## דרישות

- Mac עם Apple Silicon ו-macOS 14 ומעלה
- Xcode או Command Line Tools עם Swift 5.10 ומעלה, ו-`cmake`
- `/opt/homebrew/bin/ffmpeg`, רק לייבוא קובצי שמע

## סקריפטים

| סקריפט | פעולה |
|---|---|
| `Scripts/setup_vendors.sh` | בונה whisper.cpp v1.9.6, מוריד sherpa-onnx v2.0.4 ובונה RNNoise ב-`372f7b4` |
| `Scripts/setup_models.sh` | מתקין ארבעה מודלי תמלול ובודק SHA-256 |
| `Scripts/make_compact_model.sh` | יוצר את `ivrit-turbo-q8` מהמודל המלא |
| `Scripts/build_app.sh` | בונה, חותם, סוגר את האפליקציה הרצה ומחליף את `/Applications/JustDaber.app` |
| `Scripts/make_icons.swift` | מצייר מחדש את `AppIcon.icns` ואת `MenuBarIcon.png` ו-`MenuBarIcon@2x.png` מקובצי ה-SVG שב-`Resources/Logo`. מריצים מתיקיית הפרויקט: `swift Scripts/make_icons.swift` |

`Scripts/build_app.sh --stage-only=<תיקייה חדשה>` בונה וחותם לתוך התיקייה הזאת, בלי לסגור את האפליקציה ובלי להתקין.

`build_app.sh` אינו יוצר גיבוי. העתיקו קודם את האפליקציה הקיימת. אם ב-`/Applications` מותקנת אפליקציה בשם JustDaber עם מזהה אחר, הוא עוצר בלי לסגור אותה ובלי להחליף אותה. בלי תעודת חתימה קבועה הוא עוצר, אלא אם מעבירים `--allow-adhoc`.

## מה חסר לבנייה מאפס

1. **`JustDaberRewriteHelper`**: תהליך העזר שמפעיל את Polish ו-Smart Check, מבוסס llama.cpp. קוד המקור שלו אינו בריפו. בלעדיו `build_app.sh` ממשיך, וכל ההכתבה עובדת, אבל Polish ו-Smart Check לא זמינים.
2. **מודלים שהסקריפט לא מתקין**: `ivrit-large-v3-f16`, `DictaLM` ו-`Qwen3`. המקורות נמצאים ב-[THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).
3. **תעודת חתימה**: צריך ליצור תעודת Code Signing מקומית בשם `JustDaber Local Signing` ב-Keychain Access, או לבנות עם `--allow-adhoc`.

`Vendor/`, המודלים והגדרות המשתמש אינם ב-git.

## בדיקות

```bash
swift test -c release
```

שש בדיקות שמציירות תמונות רצות רק לפי בקשה.

| קובץ | מה נבדק |
|---|---|
| `JustDaberTests` | הבסיס: מילון, פיסוק, הדבקה, קיצורים, AI, Mix |
| `JustDaberReliabilityTests`, `JustDaberReviewTests`, `JustDaberStartRaceTests` | מרוצים, עצירה מוקדמת, נעילה, FactGuard |
| `DictationLanguageAndHistoryTests`, `RecentAndVoiceTests` | שפות, היסטוריה, Copy recent, פקודות קוליות |
| `MicrophoneRouteTests` | בחירת מיקרופון, Bluetooth, מיקרופון שחסר |
| `VoiceChannelTests`, `MicrophoneGainTests` | הכניסה שבה הקול, והגברה של מיקרופון חלש |
| `MicrophoneStartTests`, `InterfaceHoldTests` | פתיחה וסגירה של מיקרופון מדומה, צלילים, החזקת כרטיס USB ער, ⌘ ימני |
| `ComparisonAndCheckTests`, `RecordingScoreTests` | השוואת מודלים וניקוד |
| `QuietEndTests` | סוף שקט, מילים שלא נאמרו, פיסוק בחיבור בין משפטים |
| `PauseInSentenceTests` | הפסקה באמצע משפט, שלוש נקודות, אות שחוזרת בלי סוף, מילים משני צידי ההפסקה |
| `RecordingLogTests` | שמירת הקלטות: גודל, גיל, מחיקה, ביטול ומצב פרטי |
| `ScanFixesTests` | סימון זמני בלוח, ייבוא מודל שנכשל, תהליך עזר שנעצר |
| `SettingsWindowTests` | קיצורים מתנגשים, השהיה בזמן הקלטת קיצור, שמות מקשים, תפריט העריכה |
| `MenuBarMarkTests` | הסימן בשורת התפריטים: גודל, עמעום בזמן טעינה, ומה מוצג כשהקובץ חסר |
| `DesignTests` | הקפסולה והתפריט: סדר הפסים, המראה בכל מצב, מיקום, כללי סגירה. ניגודיות הטקסט בתפריט ובחלונות |
| `StudyToolsTests`, `VocabularyTests`, `TermCheckTests` | מונחים, snippets ופריקת מודלים |
| `RepeatedSentenceTests`, `MixWaitTests`, `OwnRecordingTests`, `EverydayDefectTests` | חזרות, Mix ותקלות יומיומיות |

הבדיקות אינן מכסות מיקרופון חי או הדבקה באפליקציות אמיתיות.

תמונות PNG של התפריט והקפסולה, בלי לפתוח אותם על המסך:

```bash
JUSTDABER_PREVIEW=.build/redesign-preview swift test -c release --filter DesignPreview
```

תמונות של כל שאר החלונות, הכרטיס וההודעות, עם טקסט מומצא ותיקיות זמניות:

```bash
JUSTDABER_WINDOWS=.build/redesign-windows-preview swift test -c release --filter WindowPreview
```

כלי המדידה:

```bash
swift run -c release JustDaberBench --recordings <folder>
```

```bash
swift run -c release JustDaberBench --external --runs 10
```

```bash
swift run -c release JustDaberBench --reread
```

השני פותח חלון יעד ודורש הרשאת Accessibility. השלישי קורא שוב את ההקלטות שנשמרו ב-`Recordings` ומראה איפה הטקסט שונה ממה שנשמע אז. `--only` עם חלק מהשם מגביל להקלטה אחת.
