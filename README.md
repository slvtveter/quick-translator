# QuickTranslate

Маленький переводчик EN ⇄ RU для macOS в стиле терминала: работает в фоне без иконок в строке меню и Dock,
запускается при входе в систему и открывается по **⌥ Space**,
переводит через Gemini, показывает транскрипцию, варианты и 3 примера употребления,
озвучивает слово живым голосом, даёт спросить нейросеть про слово в мини-чате,
хранит историю запросов и сохранённые слова для повторения.

## Установка и запуск

```bash
./build.sh --run        # соберёт ~/Applications/QuickTranslate.app и запустит
```

Нужны только Command Line Tools (Swift 5.10+), Xcode не нужен.

## Управление

| Клавиши | Действие |
|---|---|
| ⌥ Space | показать / спрятать окно |
| ⏎ | перевести сразу (иначе переводится само через 0,4 с после ввода) |
| Tab | перейти в строку «Спросить про …» (мини-чат о слове) |
| ⌘S | сохранить слово / убрать из сохранённых |
| ⌘⏎ | скопировать перевод и закрыть окно |
| ⌘L | библиотека; внутри Tab переключает «Недавние» / «Сохранённые» |
| ⌘1 / ⌘2 | сразу «Недавние» / «Сохранённые» |
| ⌘, | настройки: ключ Gemini, голос, автозапуск, выход |
| ⌘Q | выйти из приложения (когда окно открыто) |
| esc | назад / закрыть |

Двойной клик по приложению в `~/Applications` тоже открывает окно.
В фоне приложение не рисует ничего и почти не потребляет ресурсов (0% CPU, ~20 МБ памяти).
Если перед открытием окна скопировать слово (⌘C), оно подставится и переведётся само.
Направление определяется по буквам: кириллица переводится на английский, латиница на русский.

## Как устроено

- `Sources/TranslatorCore/` — логика без интерфейса:
  - `Models.swift` — результат перевода, сообщения чата, определение направления;
  - `GeminiClient.swift` — перевод через `gemini-3.5-flash-lite` с JSON-схемой ответа (промпт там же);
  - `ChatClient.swift` — мини-чат о слове, ответ приходит по кускам; сначала `gemini-3.5-flash`, при перегрузке — lite;
  - `SpeechClient.swift` — озвучка `gemini-3.8-flash-lite-tts`, WAV кэшируется в `…/QuickTranslate/audio`;
  - `GoogleFallback.swift` — мгновенный предварительный перевод и запасной вариант без ключа;
  - `Translator.swift` — кэш → Gemini → при ошибке Google;
  - `WordStore.swift` — SQLite: сохранённые слова, история, диалоги, кэш переводов;
  - `APIKeyStore.swift` — ключ в Keychain (сервис `quicktranslate:gemini-api-key`).
- `Sources/QuickTranslate/` — приложение: горячая клавиша (`HotKey.swift`), окно (`FloatingPanel.swift`),
  иконка приложения (`Logo.swift`), состояние (`AppModel.swift`), экраны на SwiftUI с Liquid Glass (`Views.swift`),
  запуск и автозапуск (`AppDelegate.swift`).
- `Sources/qt-check/` — проверки.

База: `~/Library/Application Support/QuickTranslate/words.sqlite`.

## Проверки

```bash
swift build --product qt-check
.build/debug/qt-check word bother   # одно слово
.build/debug/qt-check store         # база: сохранение, история, диалоги, кэш
.build/debug/qt-check fallback      # запасной перевод без ключа
.build/debug/qt-check bench         # 100 слов RU+EN, отчёт в reports/check-100.md
.build/debug/qt-check tricky        # омонимы, опечатки, сленг, идиомы → reports/tricky.md
.build/debug/qt-check chat 'give up :: чем отличается от quit?'
.build/debug/qt-check tts give up
QUICKTRANSLATE_DB=/tmp/t.sqlite ~/Applications/QuickTranslate.app/Contents/MacOS/QuickTranslate --snapshot /tmp/qtsnap
                                    # сценарий в самом приложении + PNG всех экранов + log.txt
```

## Лимиты

Бесплатный ключ Gemini: 15 запросов в минуту на модель. Если лимит кончился, перевод
показывается от Google с пометкой о причине. Повторные запросы того же слова берутся из кэша,
озвучка тоже кэшируется на диске.
