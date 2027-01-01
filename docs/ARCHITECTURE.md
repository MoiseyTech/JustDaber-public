# ארכיטקטורה

Swift Package יחיד, macOS 14 ומעלה, arm64. בלי תלויות SwiftPM. ספריות ה-C וה-C++ נבנות או מורדות אל `Vendor/`, שאינה ב-git.

הערות בקוד כמו `§7.1` או `B03` מפנות למפרט פנימי שאינו בריפו.

## מודולים

| תיקייה תחת `Sources/` | תפקיד | קבצים מרכזיים |
|---|---|---|
| `JustDaberCore` | מצב, הגדרות, טיפוסים, היסטוריה, פקודות קוליות | `SessionCoordinator`, `SettingsStore`, `Types`, `TranscriptHistory`, `RecordingLog`, `RecoveryAndMetrics`, `VoiceCommands`, `Vocabulary` |
| `JustDaberAudio` | הקלטה, ניתוב מיקרופון, VAD, סינון רעש, צלילים | `LiveAudioCapture`, `DeviceInput`, `InterfaceHold`, `MicrophoneRoute`, `VoiceChannel`, `MicrophoneGain`, `EnergyVAD`, `RNNoiseStreamProcessor`, `SystemAudioAndCues` |
| `JustDaberEngines` | מנועי תמלול, ניהול מודלים, AI מקומי | `WhisperRollingAdapter`, `SherpaStreamingAdapter`, `ModelRegistryAndPool`, `MixSecondReading`, `TermCheck`, `CommandPauses`, `LocalAIPolishService` |
| `JustDaberProcessing` | מילון, פיסוק, snippets, בדיקת עובדות | `TextProcessor`, `SegmentMerger`, `FactGuardValidator`, `CorrectionMemory` |
| `JustDaberDelivery` | הכנסת הטקסט לאפליקציה אחרת | `InsertionService`, `SmartCursorSpacer` |
| `JustDaberApp` | תפריט, חלונות, קיצורים, חיבור החלקים | `JustDaberAppMain`, `MenuBarMark` (הסימן בשורת התפריטים), `AppMenu`, `Theme` (צבעים, מידות, פינות ותנועה, במקום אחד), `ThemeControls` (הכפתורים, המתגים, השדות והקבוצות של כל החלונות), `MenuBarPopoverController` (התפריט, בחלון משלו ולא ב-`NSPopover`), `SettingsWindowController` (לוגיקה), `SettingsView` (עמודים), `FloatingHUDController`, `GlobalHotkeyManager` |
| `JustDaberBench` | כלי מדידה נפרד שאינו חלק מהאפליקציה | `BenchMain`, `ExternalTargetBenchmark`, `RecordingCheck` |
| `CWhisper`, `CSherpaOnnx`, `CRNNoise` | קובצי header של צד שלישי לגישה מ-Swift | |

`JustDaberCore` מגדיר פרוטוקולים (`ASRAdapter`, `AudioCaptureProvider`, `TextDeliveryProvider`, `TextProcessingProvider`, `ModelLeaseManaging`), והמודולים האחרים מממשים אותם. כך הבדיקות מחליפות מיקרופון, מנוע והדבקה.

## מסלול של הכתבה אחת

`SessionCoordinator` הוא actor ומכונת המצבים היחידה:

`idle → starting → recording → finalizing → delivering → idle`

1. **התחלה.** הבעלות על ההכתבה נתפסת לפני ה-`await` הראשון, וההגדרות מוקפאות. נשמר היעד (תהליך, חלון, שדה) ונבחר הפרופיל.
2. **הקלטה.** המיקרופון נפתח לפני שהמודל מוכן. שמע שנקלט בזמן הטעינה נשמר בתור ומוזן אחר כך לפי הסדר. `DeviceInput` משתמש ב-AUHAL לקלט בלבד, `VoiceChannel` בוחר את הערוץ שבו הקול, השמע מומר ל-16kHz mono Float32, ו-`MicrophoneGain` מגביר קול חלש מדי. המצב עובר ל-`recording` רק כשמגיע צליל אמיתי, או אחרי 2 שניות. `LiveAudioCapture` מחליף מיקרופון שלא נפתח, התנתק או נתקע, בלי לעצור את ההכתבה.
3. **תמלול בזמן הדיבור.** `WhisperRollingAdapter` מפענח ברקע בהפסקות או בדיבור רצוף ארוך, ומקבע טקסט יציב. בשפה קבועה משפט נחתך בהפסקה רק אחרי 5 שניות, והמשפט הבא מתחיל בדיוק מהחיתוך. שתיקה ארוכה בתוך משפט מקוצרת לחצי שנייה לפני הקריאה (`PhraseSilence`), ושלוש נקודות חסומות במודל. אחרי שלוש אותיות זהות ברצף, או אותו צליל פעמיים, המודל לא יכול להמשיך אותן (`EndlessLetter`). כך גם מילה שחזרה ארבע פעמים או משפט שחזר שלוש, ואז הקטע נקרא שוב (`EndlessPhrase`, לא ב-Mix). ברוסית המודל מקבל לפני הקריאה משפט לדוגמה עם פיסוק (`russianExample`), כי הוא ממשיך בסגנון של הטקסט שהוא רואה. חפיפה של 400 אלפיות שנייה נשארה רק בחיתוך באמצע דיבור רצוף.
4. **עצירה.** הקלט נסגר ומרוקן, וכל הדגימות נצרכות. טיוטה שלא מכסה את הסוף נקטעת, ורק הזנב הנותר מפוענח. אם אחרי החיתוך האחרון יש רק שקט (`isOnlyQuiet`), מחכים לטיוטה שכבר רצה ולא מפענחים את השקט. משפט קצר מ-5 שניות נקרא מראש בהפסקה שאחריו (`preparePhrase`, עד שלוש פעמים לכל משפט), והקריאה משמשת רק אם לא נאמר עוד דבר. ב-Mix אין המתנה לטיוטה ואין קריאה מראש.
5. **עיבוד.** snippets, מילון, פיסוק ופקודות קוליות. לפני כן, בעברית, `TermCheck` רץ בתוך המנוע בזמן שהשמע עדיין זמין.
6. **בדיקות עצירה.** פער בשמע, כתב ערבי, לולאה או עותק קטוע של משפט מובילים לכרטיס ידני ולא להדבקה.
7. **הדבקה.** בדיקה חוזרת של היעד מיד לפני הכתיבה, ואז ניסיון אחד.
8. **סיום.** שחזור ב-RAM, היסטוריה אם היא פעילה, ומדדי זמן ללא תוכן.

אחרי כל נקודת המתנה נבדק שההכתבה עדיין הפעילה. לכן `Esc`, נעילה או הכתבה חדשה לא מאפשרים לתוצאה ישנה להיכתב.

## מודלים וזיכרון

- `ModelRegistry` מחזיק את הקטלוג, הגדלים וה-SHA-256. בבדיקה הרגילה נבדקים גודל וכותרת הקובץ. חישוב SHA-256 מלא רץ רק כשמבקשים אותו.
- `ModelPool` מחזיק עד שני מודלים, מאחד טעינות מקבילות, ומגן על מודל שבשימוש כשהזיכרון בלחץ.
- `GGML_METAL_NO_RESIDENCY=1` מוגדר בהפעלה, כדי שלא יישאר thread שמתעורר ברקע.
- היציאה היא דרך `_exit(0)` אחרי שמירת הנתונים, כי ניקוי Metal של ggml קרס כשהיה מודל טעון.

## AI מקומי בתהליך נפרד

`LocalAIPolishService` מפעיל את `JustDaberRewriteHelper`, שמבוסס על llama.cpp. התהליך נפרד כי גם llama.cpp וגם whisper.cpp מביאים עותק של ggml, והסמלים היו מתנגשים. ההנחיה עוברת ב-stdin והתשובה חוזרת כ-JSON. הכתבה חדשה עוצרת את התהליך.

> קוד המקור של `JustDaberRewriteHelper` אינו בריפו. ראו [BUILD.md](BUILD.md).

## נתונים על הדיסק

הכול תחת `~/Library/Application Support/local.justdaber.JustDaber/`:

| נתיב | תוכן |
|---|---|
| `settings.json` | הגדרות, מילון, snippets ופרופילים |
| `settings-damaged.json` | עותק של קובץ הגדרות שלא נקרא, אם היה |
| `History/transcripts.json` | טקסט ההיסטוריה, הרשאות 0600, מחוץ לגיבוי המערכת |
| `History/corrections.json` | זוגות תיקון, עד 100 |
| `Models/` | משקולות המודלים |
| `Backups/` | גרסאות קודמות של האפליקציה |

הקלטות קול לא נשמרות לדיסק, אלא אם הופעל **Keep recordings for two weeks**. אז `RecordingLog` כותב אחרי ההדבקה, בתור משלו, קובץ FLAC וקובץ JSON לכל הכתבה, ב-`~/Library/Application Support/local.justdaber.JustDaber/Recordings/`. נשמר השמע שהמודל קיבל, אחרי ההגברה וסינון הרעש. ההרשאות הן 0700 לתיקייה ו-0600 לקבצים, והתיקייה לא נכללת ב-Time Machine. ניקוי לפי גיל וגודל רץ בהפעלה ואחרי הכתבות.

## רשת והרשאות

- אין קוד רשת בקוד ה-Swift של האפליקציה. ההורדות נעשות רק על ידי הסקריפטים בזמן ההתקנה.
- נדרשות הרשאות Microphone ו-Accessibility. במוצא שמע בלי שליטה בעוצמה, `OtherSoundSoftener` מעביר את השמע של שאר האפליקציות דרך JustDaber בזמן ההכתבה (Core Audio process tap), ולכן macOS מבקש גם System Audio Recording. השמע לא נשמר. קיצור של מקש בודד או כפתור עכבר משתמש במעקב אירועים.
- `WirelessOutputHolder` שולח שקט למוצא Bluetooth מרגע שהעוצמה יורדת ועד שנייה אחרי שהיא חוזרת. כ-2 שניות אחרי הצליל האחרון macOS מפסיק לשדר ל-AirPods, ועוצמה שנקבעת אחרי זה מוצגת ב-Mac אבל לא מגיעה לאוזניות.
- האפליקציה חתומה בתעודה מקומית בשם JustDaber Local Signing, כדי שההרשאות יישמרו בין בניות.
