# Vorlesung für iPad und Mac (App-Store-Version)

Native Version der App, die sich für den App Store eignet. Sie läuft auf dem iPad und
nativ auf Macs mit Apple-Chip, mit der gleichen Oberfläche (`../lecture_transcriber/ui.html`)
und den gleichen Funktionen wie die Python-App.

| Teil | Wo | Was |
|---|---|---|
| `VorlesungKit/` | Swift-Paket, plattformunabhängig | Segmentierung, Textkorrektur (§-Schreibweise), Transkript-Dateien, Export (txt/md/srt/docx), Archiv, lokaler Server für die Oberfläche |
| `Vorlesung/` | App (iPad + Mac) | Fenster mit der Oberfläche, Mikrofon, Spracherkennung mit WhisperKit, Speichern/Teilen |
| `Vorlesung.xcodeproj` | | aus `project.yml` erzeugt (siehe unten) |

Spracherkennung: [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift) mit Whisper
large-v3-turbo, also dem gleichen Modell wie die Python-App, als CoreML-Modell auf der Neural Engine.
Beim ersten Start lädt die App das Modell einmalig herunter (iPad ~630 MB, Mac mit ≥16 GB bis ~1,6 GB).
Danach optimiert iOS/macOS das Modell einmalig für das Gerät, was einige Minuten dauern kann.
Ab dann läuft alles offline.

## In Xcode öffnen und starten

Voraussetzungen: Xcode 16 oder neuer, macOS 14 oder neuer.

1. `apple/Vorlesung.xcodeproj` öffnen. Xcode lädt WhisperKit automatisch (Swift Package).
2. Target **Vorlesung** › **Signing & Capabilities**: dein **Team** wählen. Die **Bundle Identifier**
   `de.vorlesung.app` durch eine eigene ersetzen, z.B. `de.deinname.vorlesung`. Sie muss weltweit eindeutig sein.
3. Oben als Ziel **My Mac** wählen und ▶︎ drücken. Fürs iPad: das iPad per Kabel anschließen,
   auf dem iPad den Entwicklermodus aktivieren (Einstellungen › Datenschutz & Sicherheit) und als Ziel wählen.
   - Der Simulator eignet sich nur zum Anschauen der Oberfläche. Dort läuft das Modell sehr langsam.
4. Erster Test: eine kurze Aufnahme machen, pausieren, fortsetzen, beenden, exportieren,
   eine Datei transkribieren und mit Bildschirm aus aufnehmen (iPad).

Die Logik lässt sich ohne Xcode testen:

```bash
cd apple/VorlesungKit && swift test
```

Mit einem Entwicklungsserver lässt sich die Oberfläche im Browser ausprobieren. Er nutzt eine
simulierte Erkennung und kein Modell:

```bash
cd apple/VorlesungKit && swift run vorlesung-dev --input-file aufnahme.wav --platform ipad
```

`project.yml` geändert? Dann das Projekt neu erzeugen:

```bash
brew install xcodegen
```

```bash
cd apple && xcodegen
```

## Wo liegen die Daten?

- **iPad:** In der Dateien-App unter *Auf meinem iPad › Vorlesung*. Ein Ordner pro Vorlesung.
- **Mac:** `~/Library/Containers/<Bundle-ID>/Data/Documents/Vorlesungen`. Der Ordner-Knopf in der
  App öffnet ihn im Finder. Mac-Apps aus dem App Store laufen in einer „Sandbox“
  und dürfen ohne Nachfrage nur in ihren eigenen Ordner schreiben.
- Das Modell liegt unter *Application Support/Models* und wird nicht ins iCloud-Backup übernommen.

## In den App Store bringen

1. **App Store Connect** (appstoreconnect.apple.com) › Apps › **+** › Neue App. Plattformen
   **iOS** und **macOS** wählen, Name, Sprache Deutsch und die Bundle-ID aus Schritt 2 angeben.
   Mac und iPad werden so **eine** App („Universal Purchase“).
2. In Xcode die Version unter *General* setzen (Version 1.0, Build 1).
3. **Product › Archive**, einmal mit Ziel *Any iOS Device* und einmal mit *Any Mac*.
   Dann im Organizer **Distribute App › App Store Connect** wählen.
4. In **TestFlight** auf dem eigenen iPad/Mac testen.
5. Die App-Seite ausfüllen:
   - **Screenshots:** iPad 13" (2064×2752 oder 2752×2064) und Mac (z.B. 2880×1800).
   - **Beschreibung**, **Keywords** und **Support-URL**.
   - **Datenschutzrichtlinie-URL** (Pflicht). Inhalt: Alles bleibt auf dem Gerät, es wird nichts
     gesammelt, nur das Modell wird beim ersten Start von Hugging Face geladen.
   - **App-Datenschutz:** „Keine Daten erfasst“.
   - **Altersfreigabe:** Fragebogen ausfüllen, ergibt 4+.
   - **Preis** wählen. Für kostenpflichtige Apps sind Steuer- und Bankdaten nötig, siehe *Business*.
   - **EU-Händlerstatus (DSA)** angeben.
   - **Kategorie:** Bildung.
6. **Hinweise für die Prüfung** (App Review Information › Notes), zum Beispiel:
   > Beim ersten Start lädt die App das Sprachmodell (~630 MB) und bereitet es vor, das dauert einige
   > Minuten (Status unten links). Danach „Aufnahme starten“, sprechen; der Text erscheint nach
   > einigen Sekunden. Alles läuft lokal, es gibt keine Konten.
7. **Zur Prüfung einreichen.** Die Prüfung dauert meist 1–3 Tage.

Bereits erledigt:
- Mikrofon-Begründung, Hintergrund-Audio (iPad nimmt mit gesperrtem Bildschirm weiter auf)
- Sandbox und Berechtigungen (Mac)
- Datenschutz-Manifest (`PrivacyInfo.xcprivacy`)
- `ITSAppUsesNonExemptEncryption = NO`
- App-Icon für iPad und Mac
- Nur iPad (kein iPhone), Mac nur mit Apple-Chip

## Unterschiede zur Python-App

- **Spracherkennung:** WhisperKit statt mlx-whisper/faster-whisper, gleiches Modell. Pausen werden über die
  Lautstärke erkannt, nicht mit Silero-VAD. Whisper selbst verwirft zusätzlich Abschnitte ohne Sprache.
- **Gerät:** Auf dem Mac lässt sich das Mikrofon wählen (auch BlackHole für Zoom/Teams).
  Auf dem iPad stehen das eingebaute und angeschlossene Mikrofone zur Wahl.
- **Exportieren:** Auf dem Mac öffnet sich ein Sichern-Dialog. Auf dem iPad öffnet sich das Teilen-Menü
  (In Dateien sichern, AirDrop, Mail, Notiz-Apps).
- **Speicherort:** Die Python-App speichert unter `~/Vorlesungen`, die Mac-App im Sandbox-Ordner (siehe oben).
