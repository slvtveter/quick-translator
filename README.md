# QuickTranslate

Маленький переводчик EN ⇄ RU для macOS в стиле терминала: работает в фоне без иконок в строке меню и Dock,
запускается при входе в систему и открывается по **⌘⌥** (или **⌥ Space**),
переводит через Gemini, показывает транскрипцию, варианты и 3 примера употребления,
озвучивает слово живым голосом, даёт спросить нейросеть про слово в мини-чате,
хранит историю запросов и сохранённые слова для повторения.

## Установка и запуск

```bash
./build.sh --run        # соберёт ~/Applications/QuickTranslate.app и запустит
```

Ключ Gemini вставляется в настройках (⌘/) и хранится в Keychain, в репозитории его нет.
Если в связке ключей есть сертификат «QuickTranslate Local», `build.sh` подписывает им приложение,
и «Универсальный доступ» не слетает после пересборки.

Нужны только Command Line Tools (Swift 5.10+), Xcode не нужен.

## Управление

| Клавиши | Действие |
|---|---|
| ⌘⌥ (нажать и отпустить) | показать / спрятать окно; нужен «Универсальный доступ» |
| ⌥ Space | то же самое, работает без разрешений |
| ⏎ | перевести сразу (иначе переводится само через 0,4 с после ввода) |
| Tab | перейти в строку «спросить про …» (мини-чат о слове) |
| ⌘> (Ю) или ⌘→ | сохранить слово / убрать из сохранённых (также ⌘S) |
| ⌘< (Б) или ⌘← | слова: «недавние» / «сохранённые», внутри Tab переключает (также ⌘L) |
| ⌘⏎ | скопировать перевод и закрыть окно |
| ⌘/ | настройки: ключ Gemini, голос, доступ для ⌘⌥, автозапуск, выход |
| esc | назад / закрыть |

Двойной клик по приложению в `~/Applications` тоже открывает окно.
В фоне приложение не рисует ничего и почти не потребляет ресурсов (0% CPU, ~20 МБ памяти).
Выдели слово в любом приложении и нажми ⌘⌥ — оно подставится и переведётся само, копировать не нужно.
Выделение читается через Accessibility; если приложение так не отдаёт (Chrome, Electron), QuickTranslate
сам нажимает ⌘C и возвращает в буфер обмена то, что там было. Если ничего не выделено —
подставляется свежескопированный (⌘C) текст.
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

У каждой модели Gemini на бесплатном ключе свой лимит в минуту и в сутки
(например, у `gemini-3.5-flash-lite` — 500 запросов в сутки). Поэтому перевод и чат идут по цепочке
моделей на одном ключе: `gemini-3.5-flash-lite` → `gemini-3.1-flash-lite` → `gemini-3-flash-preview`
→ `gemma-4-26b-a4b-it` → `gemma-4-31b-it` (`Translator.defaultModels`, `ChatClient.defaultModels`).
Модель, упёршуюся в лимит или перегруженную, приложение пропускает до сброса её лимита.
Если недоступны все — перевод Google без примеров. Повторные запросы того же слова берутся из кэша,
озвучка тоже кэшируется на диске.

Проверка «100 слов за 10 минут»: `QT_PACE=6 .build/debug/qt-check bench`.
